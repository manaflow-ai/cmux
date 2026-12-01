//! The snapshot tiers: hot on the host's own disk (`snapshots/<id>/`), cold in an object store
//! ([`crate::store`]) so a snapshot outlives its host and restores on another.
//!
//! A snapshot's files (`vmstate`, `mem`, `rootfs.ext4`) are cut into 4 MiB chunks. A chunk that
//! is all zero (a hole in a sparse file, or guest memory never touched) is stored as nothing. Any
//! other chunk is stored once under its content address, `chunks/<sha256 of its bytes>`, zstd
//! compressed, so the chunks two snapshots share (a fork and its template, two pauses of one
//! machine) are written once. A manifest at `snapshots/<id>.json` lists each file's chunks.
//!
//! Expiry: the bucket carries an age rule on the prefix (`lifecycle_days`, set once by whoever
//! owns the bucket), so nothing outlives it unreferenced, the way 551 orphaned vendor snapshots
//! did. A push re-writes any chunk it references that is older than `lifecycle_days - ttl_days`,
//! so every chunk of a manifest lives at least `ttl_days` past its push; the manifest's
//! `expires_unix_ms` says so, and a pull refuses a manifest past it.
//!
//! A diff snapshot's push reads only the chunks its dirty pages touch: the rest are its parent's
//! entries, reused without a read or a request while the parent's chunks are fresh enough.

use std::collections::BTreeMap;
use std::os::unix::fs::FileExt as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use anyhow::{Context, Result, anyhow, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::store::ObjectStore;

pub const CHUNK: u64 = 4 << 20;
/// The files of a snapshot, in push and pull order.
pub const FILES: [&str; 3] = ["vmstate", "mem", "rootfs.ext4"];
const DAY_MS: u64 = 86_400_000;

#[derive(Debug, Clone, Copy)]
pub struct Ttl {
    /// Every manifest stays restorable at least this long after its push.
    pub ttl_days: u64,
    /// The bucket's age rule on the prefix.
    pub lifecycle_days: u64,
}

impl Default for Ttl {
    fn default() -> Self {
        Self { ttl_days: 14, lifecycle_days: 30 }
    }
}

impl Ttl {
    /// A chunk older than this is written again before a new manifest names it.
    fn refresh_after_s(self) -> u64 {
        self.lifecycle_days.saturating_sub(self.ttl_days) * 86_400
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct FileChunks {
    pub size: u64,
    /// One entry per CHUNK of the file; None is all zero.
    pub chunks: Vec<Option<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Manifest {
    pub version: u32,
    pub id: String,
    /// The snapshot's own `meta.json`, as the host wrote it.
    pub meta: serde_json::Value,
    pub chunk_bytes: u64,
    pub files: BTreeMap<String, FileChunks>,
    pub pushed_unix_ms: u64,
    pub expires_unix_ms: u64,
    /// The oldest time any chunk this names was last written; a child reuses its entries without
    /// asking the store only while this is fresh.
    pub chunks_written_since_unix_ms: u64,
}

impl Manifest {
    /// The store key of manifest `id`: a bare snapshot id, or a full key (`machines/<id>.json`).
    pub fn key(id: &str) -> String {
        if id.ends_with(".json") { id.to_owned() } else { format!("snapshots/{id}.json") }
    }
}

fn chunk_key(sha: &str) -> String {
    format!("chunks/{sha}")
}

/// What a push or pull moved, for its reply and the bench.
#[derive(Debug, Clone, Default, Serialize)]
pub struct Moved {
    /// Bytes of the files (sparse size).
    pub logical_bytes: u64,
    /// Bytes of non-zero chunks named.
    pub data_bytes: u64,
    /// Chunks put or got, and their bytes before and after compression.
    pub chunks_moved: u64,
    pub raw_bytes_moved: u64,
    pub wire_bytes_moved: u64,
    /// Chunks the store had (a HEAD hit) or the parent supplied.
    pub chunks_reused: u64,
    pub ms: f64,
    /// `raw_bytes_moved` over `ms`, in MB/s (10^6).
    pub raw_mb_s: f64,
    pub wire_mb_s: f64,
}

impl Moved {
    fn finish(&mut self, t: Instant) {
        self.ms = t.elapsed().as_secs_f64() * 1000.0;
        let s = (self.ms / 1000.0).max(1e-9);
        self.raw_mb_s = self.raw_bytes_moved as f64 / 1e6 / s;
        self.wire_mb_s = self.wire_bytes_moved as f64 / 1e6 / s;
    }
}

pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Byte ranges of data (not holes) in a sparse file, merged and sorted.
pub fn data_ranges(path: &Path) -> Result<Vec<(u64, u64)>> {
    use std::os::fd::AsRawFd as _;
    let f = std::fs::File::open(path).with_context(|| format!("open {}", path.display()))?;
    let len = f.metadata()?.len();
    let fd = f.as_raw_fd();
    let mut out = Vec::new();
    let mut pos: i64 = 0;
    let end = i64::try_from(len)?;
    while pos < end {
        // SAFETY: lseek on an fd we own; no memory is touched.
        let data = unsafe { libc::lseek(fd, pos, libc::SEEK_DATA) };
        if data < 0 {
            break; // ENXIO: no data past pos
        }
        // SAFETY: as above.
        let hole = unsafe { libc::lseek(fd, data, libc::SEEK_HOLE) };
        let hole = if hole < 0 { end } else { hole };
        out.push((data as u64, hole as u64));
        pos = hole;
    }
    Ok(out)
}

/// Build a full memory file at `out` from `base` (None: all zero) with `diff`'s data written
/// over it, the way Firecracker means a diff snapshot to be read. Returns the diff's data ranges.
pub fn merge_diff(base: Option<&Path>, diff: &Path, out: &Path) -> Result<Vec<(u64, u64)>> {
    let ranges = data_ranges(diff)?;
    let size = std::fs::metadata(diff)?.len();
    if let Some(base) = base {
        let st = std::process::Command::new("cp")
            .args(["--reflink=auto", "--sparse=always"])
            .arg(base)
            .arg(out)
            .status()?;
        if !st.success() {
            bail!("copy {} -> {}", base.display(), out.display());
        }
    }
    let dst = std::fs::OpenOptions::new().create(true).write(true).truncate(false).open(out)?;
    dst.set_len(size)?;
    let src = std::fs::File::open(diff)?;
    let mut buf = vec![0u8; CHUNK as usize];
    for &(a, b) in &ranges {
        let mut off = a;
        while off < b {
            let n = (b - off).min(CHUNK) as usize;
            let chunk =
                buf.get_mut(..n).ok_or_else(|| anyhow!("chunk of {n} bytes over its buffer"))?;
            src.read_exact_at(chunk, off)?;
            dst.write_all_at(chunk, off)?;
            off += n as u64;
        }
    }
    dst.sync_data()?;
    Ok(ranges)
}

/// Whether chunk `i` overlaps any of `ranges`.
fn touches(ranges: &[(u64, u64)], i: u64) -> bool {
    let (a, b) = (i * CHUNK, (i + 1) * CHUNK);
    ranges.iter().any(|&(x, y)| x < b && y > a)
}

/// What a push may take from the snapshot's parent instead of reading.
pub struct Parent<'a> {
    pub manifest: &'a Manifest,
    /// Data ranges of the diff that made this snapshot's `mem` from the parent's.
    pub mem_dirty: &'a [(u64, u64)],
}

/// Push the snapshot in `dir` as manifest `id`.
pub async fn push(
    store: Arc<dyn ObjectStore>,
    dir: &Path,
    id: &str,
    ttl: Ttl,
    parent: Option<Parent<'_>>,
    concurrency: usize,
) -> Result<(Manifest, Moved)> {
    let t = Instant::now();
    let meta: serde_json::Value =
        serde_json::from_slice(&tokio::fs::read(dir.join("meta.json")).await?)?;
    let now = now_ms();
    let refresh_s = ttl.refresh_after_s();
    let parent_fresh = parent
        .as_ref()
        .filter(|p| now.saturating_sub(p.manifest.chunks_written_since_unix_ms) < refresh_s * 1000);
    let mut moved = Moved::default();
    let mut oldest = now;
    if let Some(p) = parent_fresh {
        oldest = oldest.min(p.manifest.chunks_written_since_unix_ms);
    }
    let sem = Arc::new(tokio::sync::Semaphore::new(concurrency.max(1)));
    let mut files = BTreeMap::new();
    for name in FILES {
        let path = dir.join(name);
        let size =
            tokio::fs::metadata(&path).await.with_context(|| format!("{}", path.display()))?.len();
        moved.logical_bytes += size;
        let n = size.div_ceil(CHUNK);
        let reuse = parent_fresh.and_then(|p| {
            let f = p.manifest.files.get(name).filter(|f| f.size == size)?;
            (name == "mem").then_some((f, p.mem_dirty))
        });
        let data = if reuse.is_some() { Vec::new() } else { data_ranges(&path)? };
        let mut entries: Vec<Option<String>> = vec![None; n as usize];
        let mut jobs = tokio::task::JoinSet::new();
        for i in 0..n {
            if let Some((pf, dirty)) = reuse
                && !touches(dirty, i)
            {
                let prev = pf.chunks.get(i as usize).cloned().flatten();
                let reused = prev.is_some();
                *entries.get_mut(i as usize).ok_or_else(|| anyhow!("chunk {i} past {n}"))? = prev;
                if reused {
                    moved.chunks_reused += 1;
                    moved.data_bytes += CHUNK.min(size - i * CHUNK);
                }
                continue;
            }
            if reuse.is_none() && !touches(&data, i) {
                continue; // a hole
            }
            let store = Arc::clone(&store);
            let path = path.clone();
            let permit = Arc::clone(&sem).acquire_owned().await?;
            jobs.spawn(async move {
                let _permit = permit;
                let off = i * CHUNK;
                let len = CHUNK.min(size - off) as usize;
                let read =
                    tokio::task::spawn_blocking(move || -> Result<Option<(String, Vec<u8>)>> {
                        let f = std::fs::File::open(&path)?;
                        let mut buf = vec![0u8; len];
                        f.read_exact_at(&mut buf, off)?;
                        if buf.iter().all(|b| *b == 0) {
                            return Ok(None);
                        }
                        Ok(Some((hex::encode(Sha256::digest(&buf)), buf)))
                    })
                    .await??;
                let Some((sha, raw)) = read else {
                    return Ok::<_, anyhow::Error>((i, None, 0u64, 0u64, false));
                };
                let key = chunk_key(&sha);
                let fresh = matches!(store.age(&key).await?, Some(age) if age < refresh_s);
                if fresh {
                    return Ok((i, Some(sha), raw.len() as u64, 0, true));
                }
                let raw_len = raw.len() as u64;
                let wire =
                    tokio::task::spawn_blocking(move || zstd::bulk::compress(&raw, 1)).await??;
                let wire_len = wire.len() as u64;
                store.put(&key, wire).await?;
                Ok((i, Some(sha), raw_len, wire_len, false))
            });
        }
        while let Some(r) = jobs.join_next().await {
            let (i, sha, raw, wire, hit) = r??;
            if sha.is_some() {
                moved.data_bytes += raw;
                if hit {
                    moved.chunks_reused += 1;
                } else {
                    moved.chunks_moved += 1;
                    moved.raw_bytes_moved += raw;
                    moved.wire_bytes_moved += wire;
                }
            }
            *entries.get_mut(i as usize).ok_or_else(|| anyhow!("chunk {i} past {n}"))? = sha;
        }
        files.insert(name.to_owned(), FileChunks { size, chunks: entries });
    }
    // A chunk found fresh may be as old as the refresh window.
    if moved.chunks_reused > 0 && parent_fresh.is_none() {
        oldest = oldest.min(now.saturating_sub(refresh_s * 1000));
    }
    let manifest = Manifest {
        version: 1,
        id: id.to_owned(),
        meta,
        chunk_bytes: CHUNK,
        files,
        pushed_unix_ms: now,
        expires_unix_ms: now + ttl.ttl_days * DAY_MS,
        chunks_written_since_unix_ms: oldest,
    };
    store.put(&Manifest::key(id), serde_json::to_vec(&manifest)?).await?;
    moved.finish(t);
    Ok((manifest, moved))
}

pub async fn manifest(store: &dyn ObjectStore, id: &str) -> Result<Option<Manifest>> {
    let Some(b) = store.get(&Manifest::key(id)).await? else { return Ok(None) };
    let m: Manifest = serde_json::from_slice(&b).context("manifest")?;
    if m.version != 1 || m.chunk_bytes != CHUNK {
        bail!(
            "manifest {id}: version {} chunk {} is not one this host reads",
            m.version,
            m.chunk_bytes
        );
    }
    Ok(Some(m))
}

/// Pull manifest `m` into `dir` (which must not exist): files are made sparse at their sizes and
/// each non-zero chunk is fetched, checked against its address and written at its offset. The
/// manifest's meta is written last, as `meta.json`.
pub async fn pull(
    store: Arc<dyn ObjectStore>,
    m: &Manifest,
    dir: &Path,
    concurrency: usize,
) -> Result<Moved> {
    let t = Instant::now();
    if now_ms() > m.expires_unix_ms {
        bail!("snapshot {} expired at {} ms", m.id, m.expires_unix_ms);
    }
    let partial = partial_dir(dir);
    let _ = tokio::fs::remove_dir_all(&partial).await;
    tokio::fs::create_dir_all(&partial).await?;
    let mut moved = Moved::default();
    let sem = Arc::new(tokio::sync::Semaphore::new(concurrency.max(1)));
    let result = async {
        for name in FILES {
            let fc = m.files.get(name).ok_or_else(|| anyhow!("manifest {} lacks {name}", m.id))?;
            if fc.chunks.len() as u64 != fc.size.div_ceil(CHUNK) {
                bail!(
                    "manifest {}: {name} has {} chunks for {} bytes",
                    m.id,
                    fc.chunks.len(),
                    fc.size
                );
            }
            moved.logical_bytes += fc.size;
            let path = partial.join(name);
            let f = Arc::new(std::fs::File::create(&path)?);
            f.set_len(fc.size)?;
            let mut jobs = tokio::task::JoinSet::new();
            for (i, sha) in fc.chunks.iter().enumerate() {
                let Some(sha) = sha.clone() else { continue };
                let (store, f, size) = (Arc::clone(&store), Arc::clone(&f), fc.size);
                let permit = Arc::clone(&sem).acquire_owned().await?;
                jobs.spawn(async move {
                    let _permit = permit;
                    let wire = store
                        .get(&chunk_key(&sha))
                        .await?
                        .ok_or_else(|| anyhow!("chunk {sha} is missing from the store"))?;
                    let wire_len = wire.len() as u64;
                    let off = i as u64 * CHUNK;
                    let len = CHUNK.min(size - off) as usize;
                    tokio::task::spawn_blocking(move || -> Result<(u64, u64)> {
                        let raw = zstd::bulk::decompress(&wire, len)?;
                        if raw.len() != len || hex::encode(Sha256::digest(&raw)) != sha {
                            bail!("chunk {sha} does not match its address");
                        }
                        f.write_all_at(&raw, off)?;
                        Ok((len as u64, wire_len))
                    })
                    .await?
                });
            }
            while let Some(r) = jobs.join_next().await {
                let (raw, wire) = r??;
                moved.chunks_moved += 1;
                moved.data_bytes += raw;
                moved.raw_bytes_moved += raw;
                moved.wire_bytes_moved += wire;
            }
            f.sync_data()?;
        }
        tokio::fs::write(partial.join("meta.json"), serde_json::to_vec_pretty(&m.meta)?).await?;
        let _ = tokio::fs::remove_dir_all(dir).await; // an evicted snapshot's meta-only dir
        tokio::fs::rename(&partial, dir).await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_dir_all(&partial).await;
    }
    result?;
    moved.finish(t);
    Ok(moved)
}

fn partial_dir(dir: &Path) -> PathBuf {
    let mut s = dir.as_os_str().to_owned();
    s.push(".partial");
    PathBuf::from(s)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::MemStore;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("vmd-tier-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// A snapshot dir: 16 MiB memory with pages set at `pages` (offset, byte), a small vmstate
    /// and a sparse 64 MiB disk with one chunk of data.
    fn snapshot_dir(root: &Path, id: &str, pages: &[(u64, u8)]) -> PathBuf {
        let d = root.join(id);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join("vmstate"), b"vmstate-bytes").unwrap();
        let mem = std::fs::File::create(d.join("mem")).unwrap();
        mem.set_len(16 << 20).unwrap();
        for &(off, b) in pages {
            mem.write_all_at(&vec![b; 4096], off).unwrap();
        }
        let disk = std::fs::File::create(d.join("rootfs.ext4")).unwrap();
        disk.set_len(64 << 20).unwrap();
        disk.write_all_at(b"ext4!", 1024).unwrap();
        std::fs::write(d.join("meta.json"), format!(r#"{{"id":"{id}"}}"#)).unwrap();
        d
    }

    #[tokio::test]
    async fn a_pushed_snapshot_pulls_back_byte_for_byte_and_skips_zero_chunks() {
        let root = tmp("roundtrip");
        let src = snapshot_dir(&root, "snap-a", &[(0, 1), (9 << 20, 2)]);
        let store = MemStore::default();
        let s: Arc<dyn ObjectStore> = Arc::new(store.clone());
        let (m, moved) =
            push(Arc::clone(&s), &src, "snap-a", Ttl::default(), None, 4).await.unwrap();
        // mem: 2 of 4 chunks; disk: 1 of 16; vmstate: 1.
        assert_eq!(moved.chunks_moved, 4, "{moved:?}");
        assert_eq!(m.files["mem"].chunks.iter().filter(|c| c.is_some()).count(), 2);
        let dst = root.join("pulled");
        let got = manifest(&*s, "snap-a").await.unwrap().unwrap();
        pull(Arc::clone(&s), &got, &dst, 4).await.unwrap();
        for f in FILES {
            assert_eq!(
                std::fs::read(src.join(f)).unwrap(),
                std::fs::read(dst.join(f)).unwrap(),
                "{f}"
            );
        }
        assert_eq!(
            std::fs::read(dst.join("meta.json")).unwrap(),
            br#"{
  "id": "snap-a"
}"#
        );
        // A second push of the same bytes moves nothing but its manifest.
        let before = store.puts.lock().unwrap().len();
        let (_, again) = push(s, &src, "snap-a2", Ttl::default(), None, 4).await.unwrap();
        assert_eq!((again.chunks_moved, again.chunks_reused), (0, 4));
        assert_eq!(store.puts.lock().unwrap().len(), before + 1);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn a_diff_child_reads_only_its_dirty_chunks_and_rewrites_stale_ones() {
        let root = tmp("diff");
        let parent = snapshot_dir(&root, "p", &[(0, 1), (5 << 20, 3)]);
        let store = MemStore::default();
        let s: Arc<dyn ObjectStore> = Arc::new(store.clone());
        let (pm, _) = push(Arc::clone(&s), &parent, "p", Ttl::default(), None, 4).await.unwrap();
        // The child: the parent's memory with one page rewritten in chunk 3, via a diff file.
        let diff = root.join("mem.diff");
        let f = std::fs::File::create(&diff).unwrap();
        f.set_len(16 << 20).unwrap();
        f.write_all_at(&[7u8; 4096], 13 << 20).unwrap();
        let child = snapshot_dir(&root, "c", &[]);
        std::fs::remove_file(child.join("mem")).unwrap();
        let dirty = merge_diff(Some(&parent.join("mem")), &diff, &child.join("mem")).unwrap();
        assert_eq!(dirty, vec![(13 << 20, (13 << 20) + 4096)]);
        let mem = std::fs::read(child.join("mem")).unwrap();
        assert_eq!((mem[0], mem[5 << 20], mem[13 << 20], mem[4 << 20]), (1, 3, 7, 0));
        let (cm, moved) = push(
            Arc::clone(&s),
            &child,
            "c",
            Ttl::default(),
            Some(Parent { manifest: &pm, mem_dirty: &dirty }),
            4,
        )
        .await
        .unwrap();
        assert_eq!(cm.files["mem"].chunks[0], pm.files["mem"].chunks[0]);
        assert_eq!(cm.files["mem"].chunks[1], pm.files["mem"].chunks[1]);
        assert_ne!(cm.files["mem"].chunks[3], None);
        // mem chunk 3 is new; vmstate and the disk are found in the store.
        assert_eq!(moved.chunks_moved, 1, "{moved:?}");
        let dst = root.join("cp");
        pull(Arc::clone(&s), &cm, &dst, 4).await.unwrap();
        assert_eq!(std::fs::read(dst.join("mem")).unwrap(), mem);

        // A chunk past the refresh age is written again, and so is a parent's manifest past it.
        let key = chunk_key(pm.files["rootfs.ext4"].chunks[0].as_ref().unwrap());
        store.ages.lock().unwrap().insert(key.clone(), 20 * 86_400);
        let mut old = pm.clone();
        old.chunks_written_since_unix_ms = 0;
        store.puts.lock().unwrap().clear();
        push(
            s,
            &child,
            "c2",
            Ttl::default(),
            Some(Parent { manifest: &old, mem_dirty: &dirty }),
            4,
        )
        .await
        .unwrap();
        assert!(store.puts.lock().unwrap().contains(&key));
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn an_expired_or_corrupt_manifest_does_not_restore() {
        let root = tmp("expired");
        let src = snapshot_dir(&root, "x", &[(0, 9)]);
        let store = MemStore::default();
        let s: Arc<dyn ObjectStore> = Arc::new(store.clone());
        let (mut m, _) = push(Arc::clone(&s), &src, "x", Ttl::default(), None, 2).await.unwrap();
        let good = m.clone();
        m.expires_unix_ms = 1;
        assert!(pull(Arc::clone(&s), &m, &root.join("e"), 2).await.is_err());
        let sha = good.files["mem"].chunks[0].clone().unwrap();
        store
            .objects
            .lock()
            .unwrap()
            .insert(chunk_key(&sha), zstd::bulk::compress(&[1u8; 4 << 20], 1).unwrap());
        let err = pull(s, &good, &root.join("bad"), 2).await.unwrap_err();
        assert!(format!("{err:#}").contains("does not match"), "{err:#}");
        assert!(!root.join("bad").exists() && !root.join("bad.partial").exists());
        std::fs::remove_dir_all(&root).unwrap();
    }
}
