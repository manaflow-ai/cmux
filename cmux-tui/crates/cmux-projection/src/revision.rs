//! A revision (RFD 0007, open question 3): the manifest split into pieces, each a stored blob
//! named by the SHA-256 of its bytes, so a second session or a resume fetches the listing from the
//! store at data-center speed instead of from the Mac over its uplink.
//!
//! A piece is a folder's listing with the listings of its small subfolders folded in (the same
//! layout as a [`Manifest`], rooted at that folder); a subfolder too big to fold in is a stub that
//! names its own piece by hash. A folder's piece depends on nothing above it, so two revisions
//! share every piece whose subtree did not change, and one changed file rewrites the pieces on the
//! path from it to the root. The root piece's hash names the revision.
//!
//! The pieces of one revision are listed by its tree blob ([`Split::tree`]): the store's GC root
//! format (`cmux-sync-tree 1`, then one hash per line), with the root piece first.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use crate::manifest::{Entry, Kind, MAX_ENTRIES, Manifest, ROOT};
use crate::peers::{Answer, Get};

/// The first line of a tree blob (cmux-platform `TREE_HEADER`).
pub const TREE_HEADER: &str = "cmux-sync-tree 1";
/// About how many bytes of listing a piece holds before its biggest subfolders become pieces of
/// their own (a folder with more than this in one listing is one piece, however big).
const PIECE_TARGET: usize = 256 * 1024;
/// The most bytes one piece decodes to.
const MAX_PIECE_BYTES: u64 = 1024 * 1024 * 1024;
/// The largest blob the store takes (cmux-platform `MAX_BLOB_BYTES`).
pub const MAX_BLOB_BYTES: usize = 64 * 1024 * 1024;
/// Pieces fetched at once.
const PARALLEL: usize = 32;
/// Tries per piece.
const TRIES: u32 = 3;
/// How long one GET of a piece may take.
const GET_DEADLINE: Duration = Duration::from_secs(60);

/// One piece as stored.
#[derive(Serialize, Deserialize)]
struct Wire {
    entries: Vec<Entry>,
    /// Folders of `entries` whose listing is another piece: entry index and its hash.
    stubs: Vec<(u32, [u8; 32])>,
}

/// One stored piece of a revision.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Piece {
    /// The SHA-256 of `bytes`, 64 lowercase hexadecimal characters.
    pub sha256: String,
    pub bytes: Vec<u8>,
}

/// A manifest split into pieces.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Split {
    /// The hash of the root piece: the revision's name.
    pub root: String,
    /// Every distinct piece, the root first.
    pub pieces: Vec<Piece>,
}

impl Split {
    /// The tree blob that lists every piece (what a GC root registers): its header, the root's
    /// hash, then the others in hash order.
    #[must_use]
    pub fn tree(&self) -> Vec<u8> {
        let hashes: Vec<&str> = self.pieces.iter().map(|piece| piece.sha256.as_str()).collect();
        tree_of(&self.root, &hashes)
    }

    /// The root hash a tree blob names (its first hash).
    pub fn root_of_tree(tree: &[u8]) -> anyhow::Result<String> {
        let text = std::str::from_utf8(tree)?;
        let mut lines = text.lines();
        anyhow::ensure!(lines.next() == Some(TREE_HEADER), "not a tree blob");
        let root = lines.next().ok_or_else(|| anyhow::anyhow!("the tree names no revision"))?;
        anyhow::ensure!(is_sha(root), "the tree's first hash is malformed");
        Ok(root.to_owned())
    }
}

/// Formats a store GC tree blob for `root` and every distinct piece hash in `hashes`.
#[must_use]
pub fn tree_of(root: &str, hashes: &[&str]) -> Vec<u8> {
    let mut rest: Vec<&str> = hashes.iter().copied().filter(|sha| *sha != root).collect();
    rest.sort_unstable();
    let mut text = format!("{TREE_HEADER}\n{root}\n");
    for sha in rest {
        text.push_str(sha);
        text.push('\n');
    }
    text.into_bytes()
}

/// Random-access reader over manifest entries so [`split_streaming`] does not require a whole
/// [`Manifest`] in memory.
pub trait EntrySource {
    fn len(&self) -> usize;
    fn is_empty(&self) -> bool {
        self.len() == 0
    }
    fn entry(&self, index: u32) -> anyhow::Result<Option<Entry>>;
}

impl EntrySource for Manifest {
    fn len(&self) -> usize {
        self.len()
    }

    fn entry(&self, index: u32) -> anyhow::Result<Option<Entry>> {
        Ok(self.entry(index).cloned())
    }
}

/// Metadata produced by [`split_streaming`] without retaining compressed piece bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SplitSummary {
    /// The hash of the root piece: the revision's name.
    pub root: String,
    /// Distinct piece hashes emitted (the root included).
    pub piece_hashes: Vec<String>,
}

impl SplitSummary {
    /// The tree blob that lists every piece, with the root first.
    #[must_use]
    pub fn tree(&self) -> Vec<u8> {
        let hashes: Vec<&str> = self.piece_hashes.iter().map(String::as_str).collect();
        tree_of(&self.root, &hashes)
    }
}

/// The SHA-256 of `bytes`, as the store names a blob.
#[must_use]
pub fn sha256_hex(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    bytes.iter().fold(String::with_capacity(bytes.len().saturating_mul(2)), |mut out, byte| {
        let _ = write!(out, "{byte:02x}");
        out
    })
}

/// Whether `text` is a hash as the store spells one.
#[must_use]
pub fn is_sha(text: &str) -> bool {
    text.len() == 64 && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn cost(entry: &Entry) -> usize {
    40usize
        .saturating_add(entry.name.len())
        .saturating_add(entry.link.as_ref().map_or(0, String::len))
}

/// Splits `manifest` into pieces. The same listing always splits into the same pieces.
pub fn split(manifest: &Manifest) -> anyhow::Result<Split> {
    let entries = manifest.entries();
    let count = entries.len();
    // Bottom up (a child sits after its folder): how many bytes of listing a folder holds when
    // every folder below it that is not a piece of its own is folded in.
    let mut folded = vec![0usize; count];
    let mut apart = vec![false; count];
    for index in (0..count).rev() {
        let Some(folder) = entries.get(index).filter(|entry| entry.kind == Kind::Dir) else {
            continue;
        };
        let first = folder.first_child as usize;
        let children =
            entries.get(first..first.saturating_add(folder.children as usize)).unwrap_or(&[]);
        let mut total = 0usize;
        let mut open: Vec<usize> = Vec::new();
        for (at, child) in children.iter().enumerate() {
            total = total.saturating_add(cost(child));
            if child.kind == Kind::Dir {
                let child_idx = first.saturating_add(at);
                total = total.saturating_add(folded.get(child_idx).copied().unwrap_or(0));
                open.push(child_idx);
            }
        }
        if total > PIECE_TARGET {
            // The biggest first, so a few pieces carry the weight; ties by position.
            open.sort_by_key(|child| {
                (std::cmp::Reverse(folded.get(*child).copied().unwrap_or(0)), *child)
            });
            for child in open {
                if total <= PIECE_TARGET {
                    break;
                }
                let own = folded.get(child).copied().unwrap_or(0);
                if own == 0 {
                    continue;
                }
                if let Some(flag) = apart.get_mut(child) {
                    *flag = true;
                }
                // The child's listing leaves this piece; a stub (a hash) stays.
                total = total.saturating_sub(own).saturating_add(32);
            }
        }
        if let Some(slot) = folded.get_mut(index) {
            *slot = total;
        }
    }
    if let Some(root) = apart.get_mut(ROOT as usize) {
        *root = true;
    }

    // Identify leaf pieces (no child pieces below them): they are completely independent and
    // can be serialized, compressed, and SHA-256 hashed in parallel across threads.
    let mut has_child_piece = vec![false; count];
    for index in (1..count).rev() {
        let is_apart_or_parent = apart.get(index).copied().unwrap_or(false)
            || has_child_piece.get(index).copied().unwrap_or(false);
        if is_apart_or_parent
            && let Some(parent) = entries.get(index).map(|e| e.parent as usize)
            && let Some(slot) = has_child_piece.get_mut(parent)
        {
            *slot = true;
        }
    }
    let mut leaf_indices: Vec<usize> = Vec::new();
    let mut internal_indices: Vec<usize> = Vec::new();
    for index in (0..count).rev() {
        if !apart.get(index).copied().unwrap_or(false) {
            continue;
        }
        if !has_child_piece.get(index).copied().unwrap_or(false) {
            leaf_indices.push(index);
        } else {
            internal_indices.push(index);
        }
    }

    let mut hashes: HashMap<usize, [u8; 32]> =
        HashMap::with_capacity(leaf_indices.len().saturating_add(internal_indices.len()));
    let mut pieces: Vec<Piece> =
        Vec::with_capacity(leaf_indices.len().saturating_add(internal_indices.len()));
    let mut seen: HashSet<[u8; 32]> = HashSet::new();
    let mut root = String::new();

    let workers = std::thread::available_parallelism()
        .map_or(1, usize::from)
        .min(PARALLEL)
        .min(leaf_indices.len());
    if workers > 1 && leaf_indices.len() >= 4 {
        let empty_hashes: HashMap<usize, [u8; 32]> = HashMap::new();
        let next = AtomicUsize::new(0);
        type LeafOut = anyhow::Result<(usize, [u8; 32], Piece)>;
        let init_err: Mutex<Option<anyhow::Error>> = Mutex::new(None);
        let results: Mutex<Vec<Option<LeafOut>>> =
            Mutex::new((0..leaf_indices.len()).map(|_| None).collect());
        std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(|| {
                    let mut raw = Vec::new();
                    let mut encoder = match zstd::stream::raw::Encoder::new(3) {
                        Ok(e) => e,
                        Err(e) => {
                            let mut slot =
                                init_err.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                            if slot.is_none() {
                                *slot = Some(e.into());
                            }
                            next.store(leaf_indices.len(), Ordering::Relaxed);
                            return;
                        }
                    };
                    loop {
                        let pos = next.fetch_add(1, Ordering::Relaxed);
                        let Some(&index) = leaf_indices.get(pos) else { break };
                        let res = (|| -> anyhow::Result<(usize, [u8; 32], Piece)> {
                            let wire = piece_of(entries, &apart, &empty_hashes, index)?;
                            raw.clear();
                            bincode::serialize_into(&mut raw, &wire)?;
                            let bytes = compress_piece(&mut encoder, &raw)?;
                            anyhow::ensure!(
                                bytes.len() <= MAX_BLOB_BYTES,
                                "a folder's listing is too big for one blob"
                            );
                            let digest: [u8; 32] = Sha256::digest(&bytes).into();
                            let sha256 = hex(&digest);
                            Ok((index, digest, Piece { sha256, bytes }))
                        })();
                        let failed = res.is_err();
                        if let Ok(mut out) = results.lock()
                            && let Some(slot) = out.get_mut(pos)
                        {
                            *slot = Some(res);
                        }
                        if failed {
                            next.store(leaf_indices.len(), Ordering::Relaxed);
                            break;
                        }
                    }
                });
            }
        });
        if let Some(err) = init_err.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner)
        {
            return Err(err);
        }
        for slot in results.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner) {
            let (index, digest, piece) =
                slot.ok_or_else(|| anyhow::anyhow!("leaf split worker stopped early"))??;
            hashes.insert(index, digest);
            if index == ROOT as usize {
                root.clone_from(&piece.sha256);
            }
            if seen.insert(digest) {
                pieces.push(piece);
            }
        }
    } else {
        internal_indices.extend(leaf_indices);
        internal_indices.sort_unstable_by(|a, b| b.cmp(a));
    }

    // Internal pieces (and sequential fallback) deepest first, so stub hashes are ready.
    if !internal_indices.is_empty() {
        let mut raw = Vec::new();
        let mut encoder = zstd::stream::raw::Encoder::new(3)?;
        for index in internal_indices {
            let wire = piece_of(entries, &apart, &hashes, index)?;
            raw.clear();
            bincode::serialize_into(&mut raw, &wire)?;
            let bytes = compress_piece(&mut encoder, &raw)?;
            anyhow::ensure!(
                bytes.len() <= MAX_BLOB_BYTES,
                "a folder's listing is too big for one blob"
            );
            let digest: [u8; 32] = Sha256::digest(&bytes).into();
            let sha256 = hex(&digest);
            hashes.insert(index, digest);
            if index == ROOT as usize {
                root.clone_from(&sha256);
            }
            if seen.insert(digest) {
                pieces.push(Piece { sha256, bytes });
            }
        }
    }
    // The root was written last: move it to the front.
    let at = pieces
        .iter()
        .position(|piece| piece.sha256 == root)
        .ok_or_else(|| anyhow::anyhow!("no root piece"))?;
    pieces.swap(0, at);
    Ok(Split { root, pieces })
}

/// The piece rooted at folder `top`: its listing and every folded subfolder's, in layout order.
fn piece_of(
    entries: &[Entry],
    apart: &[bool],
    hashes: &HashMap<usize, [u8; 32]>,
    top: usize,
) -> anyhow::Result<Wire> {
    let head = entries.get(top).ok_or_else(|| anyhow::anyhow!("no folder {top}"))?;
    let mut out =
        Entry { name: String::new(), parent: ROOT, first_child: 0, children: 0, ..head.clone() };
    if top != ROOT as usize {
        // Its own attributes live in the folder above's entry, so they never change this piece.
        out.mode = 0;
        out.mtime_ns = 0;
        out.size = 0;
        out.link = None;
    }
    let mut local = vec![out];
    let mut stubs = Vec::new();
    let mut queue: VecDeque<(usize, usize)> = VecDeque::from([(top, 0)]);
    while let Some((global, at)) = queue.pop_front() {
        let Some(folder) = entries.get(global) else { continue };
        let first = folder.first_child as usize;
        let children =
            entries.get(first..first.saturating_add(folder.children as usize)).unwrap_or(&[]);
        let start = u32::try_from(local.len())?;
        if let Some(entry) = local.get_mut(at) {
            entry.first_child = start;
            entry.children = u32::try_from(children.len())?;
        }
        for (offset, child) in children.iter().enumerate() {
            let child_global = first.saturating_add(offset);
            let here = u32::try_from(local.len())?;
            let mut copy = child.clone();
            copy.parent = u32::try_from(at)?;
            copy.first_child = 0;
            copy.children = 0;
            local.push(copy);
            if child.kind == Kind::Dir {
                if apart.get(child_global).copied().unwrap_or(false) {
                    let hash = hashes
                        .get(&child_global)
                        .ok_or_else(|| anyhow::anyhow!("a piece below was not written"))?;
                    stubs.push((here, *hash));
                } else {
                    queue.push_back((child_global, here as usize));
                }
            }
        }
    }
    Ok(Wire { entries: local, stubs })
}

fn bit_get(bits: &[u64], index: usize) -> bool {
    bits.get(index >> 6).is_some_and(|word| (word & (1u64 << (index & 63))) != 0)
}

fn bit_set(bits: &mut [u64], index: usize) {
    if let Some(word) = bits.get_mut(index >> 6) {
        *word |= 1u64 << (index & 63);
    }
}

/// Splits `source` into identical pieces as [`split`], streaming each unique piece to `emit` and
/// dropping its compressed bytes before moving to the next piece.
pub fn split_streaming(
    source: &dyn EntrySource,
    emit: &mut dyn FnMut(Piece) -> anyhow::Result<()>,
) -> anyhow::Result<SplitSummary> {
    let count = source.len();
    anyhow::ensure!(count > 0, "no root piece");
    let mut folded = vec![0u32; count];
    let mut apart = vec![0u64; count.div_ceil(64)];
    for index in (0..count).rev() {
        let idx = u32::try_from(index)?;
        let Some(folder) = source.entry(idx)?.filter(|entry| entry.kind == Kind::Dir) else {
            continue;
        };
        let first = folder.first_child as usize;
        let children = folder.children as usize;
        let mut total = 0usize;
        let mut open: Vec<usize> = Vec::new();
        for at in 0..children {
            let child_idx = first.saturating_add(at);
            let Some(child) = source.entry(u32::try_from(child_idx)?)? else {
                continue;
            };
            total = total.saturating_add(cost(&child));
            if child.kind == Kind::Dir {
                total = total.saturating_add(folded.get(child_idx).copied().unwrap_or(0) as usize);
                open.push(child_idx);
            }
        }
        if total > PIECE_TARGET {
            open.sort_by_key(|child| {
                (std::cmp::Reverse(folded.get(*child).copied().unwrap_or(0)), *child)
            });
            for child in open {
                if total <= PIECE_TARGET {
                    break;
                }
                let own = folded.get(child).copied().unwrap_or(0) as usize;
                if own == 0 {
                    continue;
                }
                bit_set(&mut apart, child);
                total = total.saturating_sub(own).saturating_add(32);
            }
        }
        if let Some(slot) = folded.get_mut(index) {
            *slot = u32::try_from(total).unwrap_or(u32::MAX);
        }
    }
    drop(folded);
    bit_set(&mut apart, ROOT as usize);

    let mut hashes: HashMap<usize, [u8; 32]> = HashMap::new();
    let mut seen: HashSet<[u8; 32]> = HashSet::new();
    let mut piece_hashes: Vec<String> = Vec::new();
    let mut root = String::new();
    let mut raw = Vec::new();
    let mut encoder = zstd::stream::raw::Encoder::new(3)?;
    for index in (0..count).rev() {
        if !bit_get(&apart, index) {
            continue;
        }
        let wire = piece_of_source(source, &apart, &hashes, index)?;
        raw.clear();
        bincode::serialize_into(&mut raw, &wire)?;
        let bytes = compress_piece(&mut encoder, &raw)?;
        anyhow::ensure!(
            bytes.len() <= MAX_BLOB_BYTES,
            "a folder's listing is too big for one blob"
        );
        let digest: [u8; 32] = Sha256::digest(&bytes).into();
        let sha256 = hex(&digest);
        hashes.insert(index, digest);
        if index == ROOT as usize {
            root.clone_from(&sha256);
        }
        if seen.insert(digest) {
            piece_hashes.push(sha256.clone());
            emit(Piece { sha256, bytes })?;
        }
    }
    anyhow::ensure!(!root.is_empty(), "no root piece");
    if let Some(at) = piece_hashes.iter().position(|sha| sha == &root) {
        piece_hashes.swap(0, at);
    }
    Ok(SplitSummary { root, piece_hashes })
}

fn piece_of_source(
    source: &dyn EntrySource,
    apart: &[u64],
    hashes: &HashMap<usize, [u8; 32]>,
    top: usize,
) -> anyhow::Result<Wire> {
    let head =
        source.entry(u32::try_from(top)?)?.ok_or_else(|| anyhow::anyhow!("no folder {top}"))?;
    let mut out = Entry { name: String::new(), parent: ROOT, first_child: 0, children: 0, ..head };
    if top != ROOT as usize {
        out.mode = 0;
        out.mtime_ns = 0;
        out.size = 0;
        out.link = None;
    }
    let mut local = vec![out];
    let mut stubs = Vec::new();
    let mut queue: VecDeque<(usize, usize)> = VecDeque::from([(top, 0)]);
    while let Some((global, at)) = queue.pop_front() {
        let Some(folder) = source.entry(u32::try_from(global)?)? else { continue };
        let first = folder.first_child as usize;
        let children = folder.children as usize;
        let start = u32::try_from(local.len())?;
        if let Some(entry) = local.get_mut(at) {
            entry.first_child = start;
            entry.children = u32::try_from(children)?;
        }
        for offset in 0..children {
            let child_global = first.saturating_add(offset);
            let Some(mut copy) = source.entry(u32::try_from(child_global)?)? else {
                continue;
            };
            let here = u32::try_from(local.len())?;
            let is_dir = copy.kind == Kind::Dir;
            copy.parent = u32::try_from(at)?;
            copy.first_child = 0;
            copy.children = 0;
            local.push(copy);
            if is_dir {
                if bit_get(apart, child_global) {
                    let hash = hashes
                        .get(&child_global)
                        .ok_or_else(|| anyhow::anyhow!("a piece below was not written"))?;
                    stubs.push((here, *hash));
                } else {
                    queue.push_back((child_global, here as usize));
                }
            }
        }
    }
    Ok(Wire { entries: local, stubs })
}

/// Where a revision's pieces are read from.
pub trait Blobs: Sync {
    /// The blob named `sha256`, unverified.
    fn get(&self, sha256: &str) -> anyhow::Result<Vec<u8>>;
}

/// The store over HTTP: `GET {origin}/v1/sync/blobs/{sha}` with a read grant.
pub struct Store<'a> {
    pub origin: String,
    pub grant: String,
    pub http: &'a dyn Get,
}

impl Blobs for Store<'_> {
    fn get(&self, sha256: &str) -> anyhow::Result<Vec<u8>> {
        let url = format!("{}/v1/sync/blobs/{sha256}", self.origin.trim_end_matches('/'));
        let mut last = anyhow::anyhow!("the store did not answer");
        for attempt in 0..TRIES {
            if attempt > 0 {
                std::thread::sleep(Duration::from_millis(200 << attempt));
            }
            match self.http.get(&url, Some(&self.grant), GET_DEADLINE) {
                Answer::Found(bytes) => return Ok(bytes),
                Answer::Absent => anyhow::bail!("the store holds no piece {sha256}"),
                Answer::Busy | Answer::Failed => last = anyhow::anyhow!("the store failed a read"),
            }
        }
        Err(last)
    }
}

/// One piece fetched and checked.
struct Parsed {
    manifest: Manifest,
    stubs: HashMap<u32, String>,
}

/// Compresses `raw` using a reusable streaming zstd encoder, producing byte-for-byte identical
/// frames to `zstd::encode_all(raw, 3)` without reallocating a `ZSTD_CCtx` per piece.
fn compress_piece(
    encoder: &mut zstd::stream::raw::Encoder<'static>,
    raw: &[u8],
) -> anyhow::Result<Vec<u8>> {
    use zstd::stream::raw::{InBuffer, Operation as _, OutBuffer};
    encoder.reinit()?;
    let mut out =
        Vec::with_capacity(zstd::zstd_safe::compress_bound(raw.len()).min(MAX_BLOB_BYTES));
    let mut inp = InBuffer::around(raw);
    let mut scratch = [0u8; 64 * 1024];
    while inp.pos() < inp.src.len() {
        let mut ob = OutBuffer::around(&mut scratch[..]);
        encoder.run(&mut inp, &mut ob)?;
        out.extend_from_slice(ob.as_slice());
    }
    loop {
        let mut ob = OutBuffer::around(&mut scratch[..]);
        let rem = encoder.finish(&mut ob, true)?;
        out.extend_from_slice(ob.as_slice());
        if rem == 0 {
            break;
        }
    }
    Ok(out)
}

/// Decompresses a piece using a reusable streaming zstd decoder, enforcing `MAX_PIECE_BYTES`.
fn decompress_piece(
    decoder: &mut zstd::stream::raw::Decoder<'static>,
    bytes: &[u8],
    raw: &mut Vec<u8>,
) -> anyhow::Result<()> {
    use zstd::stream::raw::{InBuffer, Operation as _, OutBuffer};
    decoder.reinit()?;
    raw.clear();
    let max_len = usize::try_from(MAX_PIECE_BYTES).unwrap_or(usize::MAX);
    let mut inp = InBuffer::around(bytes);
    let mut scratch = [0u8; 64 * 1024];
    while inp.pos() < inp.src.len() {
        let mut ob = OutBuffer::around(&mut scratch[..]);
        decoder.run(&mut inp, &mut ob)?;
        let produced = ob.as_slice();
        anyhow::ensure!(raw.len().saturating_add(produced.len()) <= max_len, "piece is too large");
        raw.extend_from_slice(produced);
    }
    loop {
        let mut ob = OutBuffer::around(&mut scratch[..]);
        let rem = decoder.finish(&mut ob, true)?;
        let produced = ob.as_slice();
        anyhow::ensure!(raw.len().saturating_add(produced.len()) <= max_len, "piece is too large");
        raw.extend_from_slice(produced);
        if rem == 0 {
            break;
        }
    }
    Ok(())
}

fn parse(
    sha256: &str,
    bytes: &[u8],
    decoder: &mut zstd::stream::raw::Decoder<'static>,
    raw: &mut Vec<u8>,
) -> anyhow::Result<Parsed> {
    let digest: [u8; 32] = Sha256::digest(bytes).into();
    let hex_buf = crate::hex_32_buf(&digest);
    anyhow::ensure!(
        hex_buf.as_slice() == sha256.as_bytes(),
        "piece {sha256}: its bytes do not hash to it"
    );
    decompress_piece(decoder, bytes, raw)
        .map_err(|_| anyhow::anyhow!("piece {sha256} is too large or invalid zstd"))?;
    let wire: Wire = bincode::deserialize(raw)?;
    let manifest = Manifest::from_entries(wire.entries)?;
    let mut stubs = HashMap::with_capacity(wire.stubs.len());
    for (at, hash) in wire.stubs {
        let folder =
            manifest.entry(at).filter(|entry| entry.kind == Kind::Dir && entry.children == 0);
        anyhow::ensure!(
            folder.is_some() && at != ROOT,
            "piece {sha256}: a stub is not an empty folder"
        );
        stubs.insert(at, hex(&hash));
    }
    Ok(Parsed { manifest, stubs })
}

/// Fetches `wanted` (each checked against its hash) with [`PARALLEL`] reads at once.
fn fetch_all(
    blobs: &dyn Blobs,
    wanted: &[String],
    into: &mut HashMap<String, Parsed>,
) -> anyhow::Result<()> {
    let next = AtomicUsize::new(0);
    let done: Mutex<Vec<anyhow::Result<(String, Parsed)>>> = Mutex::new(Vec::new());
    std::thread::scope(|scope| {
        for _ in 0..PARALLEL.min(wanted.len()) {
            scope.spawn(|| {
                let mut decoder = match zstd::stream::raw::Decoder::new() {
                    Ok(d) => d,
                    Err(e) => {
                        done.lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .push(Err(e.into()));
                        next.store(wanted.len(), Ordering::Relaxed);
                        return;
                    }
                };
                let mut raw = Vec::new();
                loop {
                    let at = next.fetch_add(1, Ordering::Relaxed);
                    let Some(sha) = wanted.get(at) else { return };
                    let got = blobs
                        .get(sha)
                        .and_then(|bytes| parse(sha, &bytes, &mut decoder, &mut raw))
                        .map(|parsed| (sha.clone(), parsed));
                    let failed = got.is_err();
                    done.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(got);
                    if failed {
                        // The revision is unusable: stop taking more.
                        next.store(wanted.len(), Ordering::Relaxed);
                        return;
                    }
                }
            });
        }
    });
    for result in done.into_inner().unwrap_or_else(std::sync::PoisonError::into_inner) {
        let (sha, parsed) = result?;
        into.insert(sha, parsed);
    }
    Ok(())
}

/// The manifest of revision `root`, its pieces read from `blobs` (a level of the piece tree at a
/// time, each level in parallel) and checked against their hashes.
pub fn assemble(root: &str, blobs: &dyn Blobs) -> anyhow::Result<Manifest> {
    anyhow::ensure!(is_sha(root), "a revision is named by a SHA-256");
    let mut have: HashMap<String, Parsed> = HashMap::new();
    let mut level = vec![root.to_owned()];
    while !level.is_empty() {
        fetch_all(blobs, &level, &mut have)?;
        let mut next: Vec<String> = Vec::new();
        let mut next_seen: HashSet<&str> = HashSet::new();
        for sha in &level {
            let Some(parsed) = have.get(sha) else { continue };
            for stub in parsed.stubs.values() {
                if !have.contains_key(stub) && next_seen.insert(stub.as_str()) {
                    next.push(stub.clone());
                }
            }
        }
        level = next;
    }

    let top = have.get(root).ok_or_else(|| anyhow::anyhow!("the root piece is missing"))?;
    let first =
        top.manifest.entry(ROOT).ok_or_else(|| anyhow::anyhow!("the root piece is empty"))?;
    let est_entries: usize = have.values().map(|p| p.manifest.len()).sum();
    let mut out: Vec<Entry> = Vec::with_capacity(est_entries.min(MAX_ENTRIES));
    out.push(Entry { first_child: 0, children: 0, ..first.clone() });
    // (the folder's index in `out`, its piece, its entry in that piece)
    let mut queue: VecDeque<(u32, &Parsed, u32)> = VecDeque::from([(ROOT, top, ROOT)]);
    while let Some((global, piece, at)) = queue.pop_front() {
        // A stub's listing is its own piece's root.
        let (piece, at) = match piece.stubs.get(&at) {
            Some(sha) => {
                (have.get(sha).ok_or_else(|| anyhow::anyhow!("piece {sha} is missing"))?, ROOT)
            }
            None => (piece, at),
        };
        let (first_local, children) = piece.manifest.children(at);
        let start = u32::try_from(out.len())?;
        if let Some(folder) = out.get_mut(global as usize) {
            folder.first_child = start;
            folder.children = u32::try_from(children.len())?;
        }
        for (offset, child) in children.iter().enumerate() {
            let here = u32::try_from(out.len())?;
            out.push(Entry { parent: global, first_child: 0, children: 0, ..child.clone() });
            if child.kind == Kind::Dir {
                queue.push_back((here, piece, first_local.saturating_add(u32::try_from(offset)?)));
            }
        }
        anyhow::ensure!(out.len() <= MAX_ENTRIES, "more than {MAX_ENTRIES} paths");
    }
    Manifest::from_entries(out)
}

#[cfg(test)]
#[path = "revision_tests.rs"]
mod tests;
