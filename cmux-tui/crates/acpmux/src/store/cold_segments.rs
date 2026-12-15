//! Cold segments: a chat's sealed log segments compressed off the hot path, losslessly, and read
//! back in place (`hub/cold_segments.rs` moves them; `agents.chats.coldSegments`, off by default).
//!
//! An open chat's log only grows: 152 MB at 100k rows, every byte of it local. A segment no longer
//! written (every one but the newest; `000000`, a fork's or a moved chat's history, too, with
//! `agents.chats.coldSegmentsHistory` on, the default) is cut into chunks of
//! about [`CHUNK_RAW`] raw bytes at line ends, each its own zstd frame with its checksum, in
//! `<session>/cold-segments/NNNNNN.zst`. Its index, `events/NNNNNN.cold.idx` (each chunk's raw and
//! compressed offset and length and first seq; the raw length and SHA-256), stays beside the hot
//! segments. A 400-record page decodes one or two chunks, never the whole 8 MiB segment. Nothing
//! is dropped: the archive holds every byte the segment held, checked before the segment goes.
//!
//! Leo: "dont delete automatically but maybe we can add an option for people to opt in release
//! old chats if theyre really idle and old or store them". Compressing a sealed segment keeps
//! every byte; nothing here deletes history.
//!
//! Order, so a crash anywhere leaves a whole log ([`LocalStore::stage_cold_segments`],
//! [`LocalStore::commit_cold_segments`]):
//! 1. the archive is written under a temporary name, every chunk decoded back from the disk and
//!    checked against the segment's SHA-256, and synced (no lock held);
//! 2. it is renamed to `NNNNNN.zst` and its folder synced: an archive with no index is never read;
//! 3. the index is written under a temporary name and synced;
//! 4. under the writers' lock, and only when the segment is unchanged (same file, same length,
//!    still sealed, no cut pending, the chat not archived whole): the index is renamed into place
//!    and `events/` synced (the commit point), then the `.ndjson` removed; `events/` is synced
//!    again after the lock.
//!
//! Listing (`LocalStore::listed_files`) takes a segment from its `.ndjson` while there is one and
//! from its archive once only the index is left, so a corrupt archive whose segment is still there
//! is never read. A reader that listed the `.ndjson` before the move removed it opens the archive
//! instead ([`open_segment`]). A damaged archive is a clear error on read, never a silent gap.
//!
//! Every start (and every pass of the worker), [`LocalStore::settle_cold_segments`] finishes what a
//! crash left: a `.ndjson` beside a committed archive is removed once both read to the index's
//! SHA-256 (else the archive is set aside and the segment stays the log); an archive with no index
//! is removed only when its `.ndjson` is still there (else it is kept aside, never removed); a
//! temporary file goes.
//!
//! Readers that open a segment by path go through [`open_segment`]: forward scans, `scan_back`,
//! the kind copies (a cold segment's named by its bytes, `kind_index::Stamp::cold`, and carried
//! over from its `.ndjson` at the commit) and text copies (none for a cold segment), the v2 raw
//! reader (`log_bytes.rs`),
//! `tail_after`, and the journal's repair reads. What writes a segment in place refuses a cold one
//! by design: retention leaves it as it is and a cut that reaches into it fails
//! (`store/compact.rs`); the journal's repair skips its write-back (its bytes are the archive's,
//! synced at the commit) and refuses a cut (`journal_store/repair.rs`). The whole-chat archive
//! (`store/cold.rs`) takes a cold segment's raw bytes into `cold.zst` like any other.

use super::*;
use sha2::{Digest, Sha256};

/// How long a segment whose archive failed is left out of later passes: one bad segment (a
/// line no archive takes, a file no longer owner-only) holds back none of the newer ones, and is
/// not read again on every pass.
const SKIP_FAILED_FOR: std::time::Duration = std::time::Duration::from_secs(3600);

/// The segments whose archive failed, by chat folder, and when ([`SKIP_FAILED_FOR`]).
static FAILED: std::sync::LazyLock<
    std::sync::Mutex<HashMap<PathBuf, HashMap<u32, std::time::Instant>>>,
> = std::sync::LazyLock::new(Default::default);

/// The segments of `session` a pass leaves out now; forgets the ones past their wait.
fn failed_lately(session: &Path) -> std::collections::HashSet<u32> {
    let mut failed = FAILED.lock().unwrap_or_else(|e| e.into_inner());
    failed.retain(|_, segments| {
        segments.retain(|_, at| at.elapsed() < SKIP_FAILED_FOR);
        !segments.is_empty()
    });
    failed.get(session).map(|s| s.keys().copied().collect()).unwrap_or_default()
}

/// An archive failure that is not its segment's own (a full disk, a failed sync): every other
/// segment would fail the same way, so the pass stops and the next one tries them all again.
fn fails_every_segment(e: &anyhow::Error) -> bool {
    e.is::<SyncFailed>()
        || e.chain().any(|c| {
            c.downcast_ref::<std::io::Error>()
                .is_some_and(|io| io.kind() == std::io::ErrorKind::StorageFull)
        })
}

/// The folder beside `events/` that holds the archives.
pub(crate) const COLD_DIR: &str = "cold-segments";
/// An index's name after its segment's index (`NNNNNN.cold.idx`, in `events/`).
pub(crate) const IDX_SUFFIX: &str = ".cold.idx";
/// About how many raw bytes one chunk holds: a 400-record page of a coordinator chat is
/// 100-200 KiB.
const CHUNK_RAW: usize = 128 * 1024;
/// The most raw bytes one chunk holds: a line longer than this goes in pieces, so no chunk passes
/// the readers' bound (`segment_file::CHUNK_MAX`, `4 * CHUNK_RAW` and 1 MiB of slack).
const CHUNK_PIECE: usize = 4 * CHUNK_RAW;
const SCHEMA: &str = "acpmux.cold-seg.v1";
/// An archive whose lines name blobs (`cold_segments/blobs.rs`): a daemon that reads only v1
/// refuses it with a clear error instead of reading references as text.
const SCHEMA_BLOBS: &str = "acpmux.cold-seg.v2";
/// zstd's level when the setting names none.
pub const DEFAULT_LEVEL: i32 = 3;

/// Whether segment `000000` (a fork's or a moved chat's history, written whole by
/// `Store::history_writer`, never appended to) goes cold with the others:
/// `agents.chats.coldSegmentsHistory`, on unless set false. Forked and moved chats keep most of
/// their bytes there.
/// Written again (a failed meta save, a move received again), the new one is the log: see
/// [`supersede_history`].
static HISTORY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(true);

/// Sets [`HISTORY`] (`hub/cold_segments.rs`, from the settings at each move).
#[cfg_attr(
    test,
    allow(dead_code, reason = "test builds keep the default; the worker call is not(test)")
)]
pub(crate) fn set_history(on: bool) {
    HISTORY.store(on, std::sync::atomic::Ordering::Relaxed);
}

fn history_goes_cold() -> bool {
    HISTORY.load(std::sync::atomic::Ordering::Relaxed)
}

/// A `000000` just renamed into `events` (`Store::history_writer`'s commit, under the writers'
/// lock, so a move's commit, which checks and removes the segment under it too, never removes the
/// new one) supersedes a cold archive of the old one: its index goes aside, so the next settle
/// removes the archive as never committed. A crash before this leaves both; the settle then sets
/// the archive aside for `000000`, whose rewrite always wins.
pub(crate) fn supersede_history(events: &Path) -> Result<()> {
    let idx = events.join(format!("{:06}{IDX_SUFFIX}", 0));
    if crate::home_fs::try_exists_nofollow(&idx)? {
        let aside = events.join(format!("{:06}{IDX_SUFFIX}.superseded-{}", 0, now_ms()));
        crate::home_fs::rename(&idx, &aside)?;
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Index {
    schema: String,
    pub(crate) raw_len: u64,
    pub(crate) comp_len: u64,
    pub(crate) sha256: String,
    level: i32,
    compress_ms: u64,
    /// `[raw_off, raw_len, comp_off, comp_len, first_seq]`.
    chunks: Vec<[u64; 5]>,
    /// The blobs its lines name (`cold-blobs/`, `blobs.rs`), sorted; empty in a v1 archive.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) blobs: Vec<String>,
}

impl Index {
    /// The blobs' folder its chunks expand from, for a chat folder `session`; None in a v1
    /// archive, whose chunks are the segment's bytes as they are.
    fn blob_dir(&self, session: &Path) -> Option<PathBuf> {
        (!self.blobs.is_empty()).then(|| blobs::dir(session))
    }
}

/// A chat id names one folder under `sessions/`: one plain path component, never `..`, a
/// separator or an absolute path, so a warm or settle never reaches outside its chat
/// (#43562 review F1).
pub(crate) fn plain_chat_id(id: &str) -> Result<()> {
    let mut parts = Path::new(id).components();
    let plain =
        matches!((parts.next(), parts.next()), (Some(std::path::Component::Normal(_)), None))
            && !id.contains(['/', '\\', '\0']);
    anyhow::ensure!(plain, "{id:?} is not a chat id");
    Ok(())
}

pub(crate) fn idx_path(session: &Path, index: u32) -> PathBuf {
    session.join("events").join(format!("{index:06}{IDX_SUFFIX}"))
}

pub(crate) fn zst_path(session: &Path, index: u32) -> PathBuf {
    session.join(COLD_DIR).join(format!("{index:06}.zst"))
}

fn ndjson_path(session: &Path, index: u32) -> PathBuf {
    session.join("events").join(format!("{index:06}.ndjson"))
}

/// The segment index an index file's name names (`NNNNNN.cold.idx`).
pub(crate) fn idx_index(name: &str) -> Option<u32> {
    let stem = name.strip_suffix(IDX_SUFFIX)?;
    (stem.len() == 6 && stem.bytes().all(|b| b.is_ascii_digit())).then(|| stem.parse().ok())?
}

/// Whether `path` is a cold segment's archive.
pub(crate) fn is_cold(path: &Path) -> bool {
    path.extension().is_some_and(|e| e == "zst")
}

/// The chat folder and segment index of a segment's path (`<session>/events/NNNNNN.ndjson` or
/// `<session>/cold-segments/NNNNNN.zst`).
fn session_and_index(path: &Path) -> Option<(&Path, u32)> {
    let index = path.file_stem()?.to_str()?;
    let index = index.strip_suffix(".ndjson").unwrap_or(index);
    let index: u32 = (index.len() == 6).then(|| index.parse().ok())??;
    Some((path.parent()?.parent()?, index))
}

/// Reads a committed index; an error says which and why.
pub(crate) fn read_index(session: &Path, index: u32) -> Result<Index> {
    let path = idx_path(session, index);
    let text = crate::home_fs::private_state_file(&path)
        .and_then(|mut f| {
            let mut text = Vec::new();
            f.read_to_end(&mut text)?;
            Ok(text)
        })
        .with_context(|| format!("read the index of cold segment {}", path.display()))?;
    let doc: Index = serde_json::from_slice(&text)
        .with_context(|| format!("the index of cold segment {} does not read", path.display()))?;
    anyhow::ensure!(
        doc.schema == SCHEMA || (doc.schema == SCHEMA_BLOBS && !doc.blobs.is_empty()),
        "cold segment index {} has schema {:?}",
        path.display(),
        doc.schema
    );
    // Its chunks cover the segment from 0 to its raw length, in order, with no gap or overlap:
    // a gap would read as the segment's end, history gone with no error (#43562 review F4).
    let mut next = 0u64;
    for chunk in &doc.chunks {
        anyhow::ensure!(
            chunk[0] == next && chunk[1] > 0,
            "the index of cold segment {} does not cover byte {next}",
            path.display()
        );
        next = chunk[0].saturating_add(chunk[1]);
    }
    anyhow::ensure!(
        next == doc.raw_len,
        "the index of cold segment {} covers {next} of {} bytes",
        path.display(),
        doc.raw_len
    );
    Ok(doc)
}

pub(crate) mod blobs;
mod segment_file;
use segment_file::{ChunkDecoder, ChunkEncoder};
pub(crate) use segment_file::{SegmentFile, open_segment};

/// Whether the archive at `zst` decodes to `index`'s bytes (its SHA-256 and length).
fn archive_holds(zst: &Path, index: &Index) -> Result<()> {
    let mut file = crate::config::private_state_file(zst)?;
    let blob_dir = session_and_index(zst).and_then(|(session, _)| index.blob_dir(session));
    let (mut decoder, mut bytes) =
        (ChunkDecoder::new(&file, blob_dir)?, Vec::with_capacity(CHUNK_RAW));
    let mut hash = Sha256::new();
    let mut raw = 0u64;
    for (i, chunk) in index.chunks.iter().enumerate() {
        anyhow::ensure!(chunk[0] == raw, "chunk {i} starts at {} where {raw} was due", chunk[0]);
        decoder.decode_into(&mut file, chunk, &mut bytes).with_context(|| format!("chunk {i}"))?;
        raw += bytes.len() as u64;
        hash.update(&bytes);
    }
    anyhow::ensure!(raw == index.raw_len, "{raw} bytes where the index says {}", index.raw_len);
    anyhow::ensure!(hex(&hash.finalize()) == index.sha256, "its bytes are not the segment's");
    Ok(())
}

/// Checks that the cold segment whose archive is at `zst` decodes whole to what its index records:
/// every chunk in order, its raw length and its SHA-256. A whole-chat archive (`store/cold.rs`)
/// copies a cold segment through its index's `rawLen` and then drops the segment archive, so an
/// index damaged to a shorter length, still valid JSON, would otherwise archive only a prefix of
/// the history (#43562 review F1 at 8dd36113).
pub(crate) fn verify_cold(zst: &Path) -> Result<()> {
    let (session, index) = session_and_index(zst)
        .with_context(|| format!("{} is not a cold segment's archive", zst.display()))?;
    let doc = read_index(session, index)?;
    archive_holds(zst, &doc)
        .with_context(|| format!("cold segment {} does not decode to its index", zst.display()))
}

/// The SHA-256 and length of the file at `path`.
fn file_hash(path: &Path) -> Result<(String, u64)> {
    let mut file = crate::config::private_state_file(path)?;
    let mut hash = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut len = 0u64;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            return Ok((hex(&hash.finalize()), len));
        }
        hash.update(buf.get(..n).unwrap_or_default());
        len += n as u64;
    }
}

/// The file a segment is: its device and inode (its length alone elsewhere).
fn file_of(meta: &std::fs::Metadata) -> (u64, u64) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (meta.dev(), meta.ino())
    }
    #[cfg(not(unix))]
    {
        let _ = meta;
        (0, 0)
    }
}

fn hex(digest: &[u8]) -> String {
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn is_not_found(e: &std::io::Error) -> bool {
    e.kind() == std::io::ErrorKind::NotFound
}

/// A unique temporary name beside `path`, of the store whose tag is `tag` (`LocalStore::cold_tag`).
fn tmp_of(path: &Path, tag: &str) -> PathBuf {
    static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    path.with_file_name(format!("{name}.tmp-{tag}-{n}"))
}

/// Tests: the steps of a move a crash can stop after ([`crash_after`]).
#[cfg(test)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Step {
    /// The temporary archive is written, not yet checked or synced.
    Written,
    /// The archive is checked, synced and renamed into place; no index.
    Renamed,
    /// The index is written under its temporary name.
    IndexStaged,
    /// The index is in place and synced (committed); the `.ndjson` is still there.
    Committed,
    /// The `.ndjson` is removed; `events/` not synced since.
    Removed,
    /// A warm: the decoded segment is written under its temporary name, not yet checked.
    WarmWritten,
    /// A warm: the `.ndjson` is in place beside its index and archive.
    WarmPlaced,
    /// A warm: the index is removed (committed); the archive is still there.
    WarmCommitted,
}

#[cfg(test)]
thread_local! {
    /// Tests: a move on this thread "crashes" after this step: it stops there and leaves every
    /// file as it is, temporary ones too.
    pub(crate) static CRASH_AFTER: std::cell::Cell<Option<Step>> = const { std::cell::Cell::new(None) };
    /// Tests: the archive's write on this thread fails as a full disk does after this many bytes.
    pub(crate) static DISK_FULL_AFTER: std::cell::Cell<Option<u64>> = const { std::cell::Cell::new(None) };
    /// Tests: this thread flips a byte of the temporary archive before it is checked.
    pub(crate) static FLIP_BEFORE_CHECK: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// Tests: the raw bytes of the chunks this thread decoded.
    pub(crate) static DECODED: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Tests: a warm on this thread stops once its `.ndjson` is in place beside its index and
    /// archive, before the index goes.
    pub(crate) static HOLD_WARM_PLACED: super::log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
    /// Tests: a settle on this thread stops once it checked a `.ndjson` against its committed
    /// archive, before it removes the `.ndjson`.
    pub(crate) static HOLD_SETTLE_BEFORE_REMOVE: super::log_sync::HoldSlot =
        const { std::cell::RefCell::new(None) };
}

/// A segment's archive that did not decode back to the segment (`write_archive`): that segment
/// stays plain, and the move goes on to the chat's next one (`stage_cold_segments`).
#[derive(Debug)]
pub(crate) struct ReadBack;

impl std::fmt::Display for ReadBack {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the archive does not decode back to the segment")
    }
}

impl std::error::Error for ReadBack {}

/// An injected crash ([`Step`]).
#[derive(Debug)]
pub(crate) struct Crash;

impl std::fmt::Display for Crash {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("an injected crash (a test)")
    }
}

impl std::error::Error for Crash {}

#[cfg(test)]
fn crash_after(step: Step) -> bool {
    CRASH_AFTER.with(|c| c.get() == Some(step))
}

/// A writer that fails as a full disk does once [`DISK_FULL_AFTER`] bytes went through it.
struct Out {
    file: File,
    #[cfg(test)]
    left: Option<u64>,
}

impl Write for Out {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        #[cfg(test)]
        if let Some(left) = self.left.as_mut() {
            if *left < buf.len() as u64 {
                let n = usize::try_from(*left).unwrap_or(0);
                if n > 0 {
                    self.file.write_all(&buf[..n])?;
                }
                *left = 0;
                return Err(std::io::Error::new(
                    std::io::ErrorKind::StorageFull,
                    "no space left on device (a test)",
                ));
            }
            *left -= buf.len() as u64;
        }
        self.file.write(buf)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.file.flush()
    }
}

/// One sealed segment's archive, written, checked and synced, not in place yet.
struct StagedSegment {
    index: u32,
    src: PathBuf,
    len: u64,
    file: (u64, u64),
    doc: Index,
    /// The temporary archive (none once renamed into place).
    tmp: Option<PathBuf>,
}

/// Sealed segments' archives staged by [`LocalStore::stage_cold_segments`]. Dropping it removes
/// what is not committed (unless a test crashed it).
pub struct StagedColdSegments {
    session: PathBuf,
    segments: Vec<StagedSegment>,
    /// More sealed segments than were staged wait.
    pub(crate) more: bool,
    /// The chat's newest journal record when the pass staged (`store/journal_store.rs`): every
    /// line of the staged segments is at or before it.
    pub(super) lsn: Option<u64>,
    /// Tests: a crash keeps every file where it was.
    crashed: bool,
}

impl StagedColdSegments {
    /// The segments staged.
    pub fn indexes(&self) -> Vec<u32> {
        self.segments.iter().map(|s| s.index).collect()
    }
}

impl Drop for StagedColdSegments {
    fn drop(&mut self) {
        if self.crashed {
            return;
        }
        for tmp in self.segments.iter().filter_map(|s| s.tmp.as_ref()) {
            let _ = crate::home_fs::remove_file(tmp);
        }
    }
}

/// What a warm brought back ([`LocalStore::warm_cold_segments`]).
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct ColdWarmed {
    /// Segments that are plain `.ndjson` again.
    pub segments: u64,
    /// Their raw bytes, and what their archives took.
    pub raw: u64,
    pub comp: u64,
    /// Segments left cold, each with why: an archive that does not decode to its index, or a
    /// write that failed. Each stays as it was, readable or a clear error, never removed.
    pub left: Vec<(u32, String)>,
    /// The chat is archived whole (`store/cold.rs`): opening it brings its log back first.
    pub archived_whole: bool,
}

/// What a commit put in place.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct ColdMoved {
    pub segments: u64,
    pub raw: u64,
    pub comp: u64,
}

/// Writes segment `src`'s archive under a temporary name in `dir`, decodes it back from the disk
/// and checks it, and syncs it. On an error nothing is left (unless a test crashed it).
fn write_archive(
    src: &Path,
    dst: &Path,
    level: i32,
    tag: &str,
) -> Result<(PathBuf, Index, u64, (u64, u64))> {
    let started = std::time::Instant::now();
    let source = crate::config::private_state_file(src)?;
    let meta = source.metadata()?;
    let (len, file) = (meta.len(), file_of(&meta));
    let tmp = tmp_of(dst, tag);
    // Tests only: an injected crash keeps the temporary archive.
    #[cfg_attr(not(test), allow(unused_mut))]
    let mut crashed = false;
    let written = (|| -> Result<Index> {
        let mut reader = BufReader::with_capacity(256 * 1024, (&source).take(len));
        let mut out = Out {
            file: open_private_append(&tmp)?,
            #[cfg(test)]
            left: DISK_FULL_AFTER.with(std::cell::Cell::get),
        };
        let mut hash = Sha256::new();
        let (mut chunks, mut raw_off, mut comp_off) = (Vec::new(), 0u64, 0u64);
        let mut encoder = ChunkEncoder::new(level)?;
        // The segment's bytes (`chunk`) and, beside them, the same lines with their long strings
        // as blob references (`packed`, `blobs.rs`); a chunk with references is stored packed.
        let mut chunk = Vec::with_capacity(CHUNK_RAW + 64 * 1024);
        let mut packed = Vec::with_capacity(CHUNK_RAW + 64 * 1024);
        let mut has_refs = false;
        let mut packer = session_and_index(dst)
            .filter(|_| blobs::on())
            .map(|(session, _)| blobs::Packer::new(session, level));
        let mut named = std::collections::BTreeSet::new();
        let mut line = Vec::new();
        let mut first: Option<u64> = None;
        let mut flush = |chunk: &mut Vec<u8>,
                         packed: &mut Vec<u8>,
                         has_refs: &mut bool,
                         packer: &mut Option<blobs::Packer>,
                         first: &mut Option<u64>,
                         out: &mut Out|
         -> Result<()> {
            if chunk.is_empty() {
                return Ok(());
            }
            let refs = packer.as_mut().map(|p| std::mem::take(&mut p.chunk)).unwrap_or_default();
            // A chunk with a line that holds a raw `MARK` byte (never one the store wrote) is
            // stored as it is: a reader expands only a chunk that decodes short.
            let packed_ok = *has_refs && memchr::memchr(blobs::MARK, chunk).is_none();
            let comp = encoder.encode(if packed_ok { packed } else { chunk })?;
            if packed_ok {
                named.extend(refs);
            }
            out.write_all(comp)?;
            chunks.push([
                raw_off,
                chunk.len() as u64,
                comp_off,
                comp.len() as u64,
                first.unwrap_or(0),
            ]);
            raw_off += chunk.len() as u64;
            comp_off += comp.len() as u64;
            chunk.clear();
            packed.clear();
            *has_refs = false;
            *first = None;
            Ok(())
        };
        loop {
            line.clear();
            if reader.read_until(b'\n', &mut line)? == 0 {
                break;
            }
            hash.update(&line);
            anyhow::ensure!(
                line.len() as u64 <= segment_file::LINE_MAX,
                "{} holds a {}-byte line, past the {} a cold segment takes",
                src.display(),
                line.len(),
                segment_file::LINE_MAX
            );
            // Its long strings as blobs: the line whole, in one chunk, however long it was.
            let short = match packer.as_mut() {
                Some(p) => p.pack(&line, CHUNK_PIECE)?,
                None => None,
            };
            if let Some(short) = short {
                if !chunk.is_empty() && chunk.len() + line.len() > CHUNK_RAW {
                    flush(
                        &mut chunk,
                        &mut packed,
                        &mut has_refs,
                        &mut packer,
                        &mut first,
                        &mut out,
                    )?;
                    // The flush took the chunk's names; this line's go with the next chunk.
                }
                if first.is_none() {
                    first = record_seq(&line);
                }
                chunk.extend_from_slice(&line);
                packed.extend_from_slice(&short);
                has_refs = true;
                if chunk.len() >= CHUNK_RAW {
                    flush(
                        &mut chunk,
                        &mut packed,
                        &mut has_refs,
                        &mut packer,
                        &mut first,
                        &mut out,
                    )?;
                }
                continue;
            }
            // A line that would carry the chunk past `CHUNK_RAW` starts the next one, so a long
            // line is a chunk on its own and every chunk's first seq is a line's.
            if !chunk.is_empty() && chunk.len() + line.len() > CHUNK_RAW {
                flush(&mut chunk, &mut packed, &mut has_refs, &mut packer, &mut first, &mut out)?;
            }
            if first.is_none() {
                first = record_seq(&line);
            }
            // A line longer than a chunk may hold goes in pieces of at most [`CHUNK_PIECE`]. Whole,
            // its chunk passed `CHUNK_MAX`, never read back, and its segment, the oldest still hot,
            // stopped every later one going cold (2026-12-09: a 1.6 MB line in segment 30 of
            // a coordinator chat; 28 of its 1,151 segments cold). A chunk that
            // starts inside a line names no first seq (0), so `offset_of_seq` scans its segment.
            let mut rest = line.as_slice();
            while chunk.len() + rest.len() > CHUNK_PIECE {
                let (head, tail) = rest.split_at(CHUNK_PIECE - chunk.len());
                chunk.extend_from_slice(head);
                packed.extend_from_slice(head);
                rest = tail;
                flush(&mut chunk, &mut packed, &mut has_refs, &mut packer, &mut first, &mut out)?;
                first = Some(0);
            }
            chunk.extend_from_slice(rest);
            packed.extend_from_slice(rest);
            if chunk.len() >= CHUNK_RAW {
                flush(&mut chunk, &mut packed, &mut has_refs, &mut packer, &mut first, &mut out)?;
            }
        }
        flush(&mut chunk, &mut packed, &mut has_refs, &mut packer, &mut first, &mut out)?;
        anyhow::ensure!(raw_off == len, "{} got shorter while it was read", src.display());
        drop(flush);
        let blobs: Vec<String> = named.into_iter().collect();
        let doc = Index {
            schema: if blobs.is_empty() { SCHEMA } else { SCHEMA_BLOBS }.into(),
            raw_len: raw_off,
            comp_len: comp_off,
            sha256: hex(&hash.finalize()),
            level,
            compress_ms: u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
            chunks,
            blobs,
        };
        out.flush()?;
        drop(out);
        #[cfg(test)]
        if crash_after(Step::Written) {
            crashed = true;
            return Err(Crash.into());
        }
        #[cfg(test)]
        if FLIP_BEFORE_CHECK.with(std::cell::Cell::get) {
            let mut bytes = std::fs::read(&tmp)?;
            let at = bytes.len() / 2;
            bytes[at] ^= 0x5a;
            crate::home_fs::write(&tmp, &bytes)?;
        }
        // Every chunk decoded back from the disk and checked before anything is in place.
        archive_holds(&tmp, &doc)
            .context(ReadBack)
            .with_context(|| format!("the archive of {} does not read back", src.display()))?;
        let synced = crate::config::private_state_file(&tmp)?;
        synced.sync_all().map_err(SyncFailed)?;
        drop_cache_of(&synced);
        Ok(doc)
    })();
    drop_cache_of(&source);
    match written {
        Ok(doc) => Ok((tmp, doc, len, file)),
        Err(e) => {
            if !crashed {
                let _ = crate::home_fs::remove_file(&tmp);
            }
            Err(e)
        }
    }
}

fn drop_cache_of(file: &File) {
    compact::drop_cache(file);
}

/// Decodes cold segment `index` of `session` into a temporary file beside its index, checks it
/// against the index's length and SHA-256, and syncs it. On an error nothing is left (unless a
/// test crashed it). The temporary name holds `.cold.idx` and `.tmp-`, so a settle removes it.
fn write_warm(session: &Path, index: u32, tag: &str) -> Result<(PathBuf, Index)> {
    let doc = read_index(session, index)?;
    let zst = zst_path(session, index);
    let tmp = tmp_of(&session.join("events").join(format!("{index:06}{IDX_SUFFIX}.warm")), tag);
    #[cfg_attr(not(test), allow(unused_mut))]
    let mut crashed = false;
    let written = (|| -> Result<()> {
        let mut archive = crate::config::private_state_file(&zst)
            .with_context(|| format!("open cold segment {}", zst.display()))?;
        let mut out = Out {
            file: open_private_append(&tmp)?,
            #[cfg(test)]
            left: DISK_FULL_AFTER.with(std::cell::Cell::get),
        };
        let (mut decoder, mut bytes) =
            (ChunkDecoder::new(&archive, doc.blob_dir(session))?, Vec::with_capacity(CHUNK_RAW));
        let mut hash = Sha256::new();
        let mut raw = 0u64;
        for (i, chunk) in doc.chunks.iter().enumerate() {
            anyhow::ensure!(
                chunk[0] == raw,
                "chunk {i} starts at {} where {raw} was due",
                chunk[0]
            );
            decoder.decode_into(&mut archive, chunk, &mut bytes).with_context(|| {
                format!("cold segment {} is damaged at chunk {i}", zst.display())
            })?;
            hash.update(&bytes);
            raw += bytes.len() as u64;
            out.write_all(&bytes)?;
        }
        out.flush()?;
        drop(out);
        drop_cache_of(&archive);
        #[cfg(test)]
        if crash_after(Step::WarmWritten) {
            crashed = true;
            return Err(Crash.into());
        }
        anyhow::ensure!(
            raw == doc.raw_len && hex(&hash.finalize()) == doc.sha256,
            "cold segment {} does not decode to its segment's bytes",
            zst.display()
        );
        let synced = crate::config::private_state_file(&tmp)?;
        anyhow::ensure!(synced.metadata()?.len() == raw, "{} was cut short", tmp.display());
        synced.sync_all().map_err(SyncFailed)?;
        drop_cache_of(&synced);
        Ok(())
    })();
    match written {
        Ok(()) => Ok((tmp, doc)),
        Err(e) => {
            if !crashed {
                let _ = crate::home_fs::remove_file(&tmp);
            }
            Err(e)
        }
    }
}

impl LocalStore {
    /// Writes the archives of at most `max` of `id`'s sealed segments that are still hot, oldest
    /// first, beside them (module docs, steps 1-2). None when there is none, the chat is archived
    /// whole, or a cut is pending. Refused once the store is sealed.
    pub(super) fn stage_cold_segments(
        &self,
        id: &str,
        max: usize,
        level: i32,
    ) -> Result<Option<StagedColdSegments>> {
        let _sealed = self.unsealed(id)?;
        if self.is_cold(id) {
            return Ok(None);
        }
        let (segments, cut_pending, _) = self.listed_files(id)?;
        if cut_pending {
            return Ok(None);
        }
        let newest = segments.last().map_or(0, |(i, _)| *i);
        let session = self.dir(id);
        let failed = failed_lately(&session);
        let todo = segments
            .into_iter()
            .filter(|(i, path)| {
                (*i > 0 || history_goes_cold())
                    && *i < newest
                    && !is_cold(path)
                    && !failed.contains(i)
            })
            .collect::<Vec<_>>();
        if todo.is_empty() {
            return Ok(None);
        }
        crate::config::private_state_dir(&session.join(COLD_DIR))?;
        let mut staged = StagedColdSegments {
            session: session.clone(),
            segments: Vec::new(),
            more: false,
            lsn: None,
            crashed: false,
        };
        let mut skipped = None;
        let mut todo = todo.into_iter();
        for (index, src) in todo.by_ref() {
            let dst = zst_path(&session, index);
            match write_archive(&src, &dst, level, &self.cold_tag) {
                Ok((tmp, doc, len, file)) => {
                    staged.segments.push(StagedSegment {
                        index,
                        src,
                        len,
                        file,
                        doc,
                        tmp: Some(tmp),
                    });
                    if staged.segments.len() >= max {
                        break;
                    }
                }
                Err(e) if e.is::<Crash>() || fails_every_segment(&e) => {
                    staged.crashed = e.is::<Crash>();
                    return Err(e);
                }
                // This segment's own failure: it stays hot, as it is, and the newer ones go on.
                Err(e) => {
                    tracing::warn!(segment = %src.display(), "cold segments: left hot: {e:#}");
                    FAILED
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .entry(session.clone())
                        .or_default()
                        .insert(index, std::time::Instant::now());
                    skipped = Some(e);
                }
            }
        }
        staged.more = todo.len() > 0;
        match skipped {
            // Every segment it tried failed: the last failure, as a pass that moved none.
            Some(e) if staged.segments.is_empty() => Err(e),
            _ if staged.segments.is_empty() => Ok(None),
            _ => Ok(Some(staged)),
        }
    }

    /// Puts staged archives in place (module docs, steps 2-4), each segment its own commit, oldest
    /// first; stops at the first segment that changed, went, or is the newest now. What it moved.
    pub(super) fn commit_cold_segments(
        &self,
        id: &str,
        mut staged: StagedColdSegments,
    ) -> Result<ColdMoved> {
        let mut moved = ColdMoved::default();
        let session = staged.session.clone();
        let events = session.join("events");
        let cold_dir = session.join(COLD_DIR);
        // `cold-segments/` may be new (`stage_cold_segments` makes it): its entry in the chat's
        // folder is on the disk before any segment goes, or a power loss could keep the removal
        // and lose the folder its archive is in (#43562 review F2, P3-F1). Whether or not the
        // journal's checkpoint synced anything (`prepare_cold_segments` does nothing for history
        // it already covers).
        if !staged.segments.is_empty() {
            sync_directory(&session)?;
        }
        for at in 0..staged.segments.len() {
            let _sealed = self.unsealed(id)?;
            let Some(s) = staged.segments.get_mut(at) else { break };
            let (index, src, len, file) = (s.index, s.src.clone(), s.len, s.file);
            let (raw_len, comp_len, ms) = (s.doc.raw_len, s.doc.comp_len, s.doc.compress_ms);
            let cold_stamp = super::kind_index::Stamp::cold(&s.doc);
            // The segment as it is now, held open so its copy can be carried over once it is
            // gone; only the file the commit checks below (same device, inode and length).
            let held = crate::config::private_state_file(&src).ok();
            let doc = serde_json::to_vec(&s.doc)?;
            let tmp = s.tmp.take();
            let dst = zst_path(&session, index);
            // 2: the archive in place, with no index yet: never read, and removed by a settle
            // while its segment is still there.
            if let Some(tmp) = tmp {
                if let Err(e) = crate::home_fs::rename(&tmp, &dst) {
                    let _ = crate::home_fs::remove_file(&tmp);
                    return Err(e.into());
                }
                sync_directory(&cold_dir)?;
            }
            #[cfg(test)]
            if crash_after(Step::Renamed) {
                staged.crashed = true;
                return Err(Crash.into());
            }
            // 3: the index, synced under its temporary name.
            let idx = idx_path(&session, index);
            let idx_tmp = tmp_of(&idx, &self.cold_tag);
            let written = (|| -> Result<()> {
                let mut file = open_private_append(&idx_tmp)?;
                file.write_all(&doc)?;
                file.sync_all().map_err(SyncFailed)?;
                Ok(())
            })();
            if let Err(e) = written {
                let _ = crate::home_fs::remove_file(&idx_tmp);
                let _ = crate::home_fs::remove_file(&dst);
                return Err(e);
            }
            #[cfg(test)]
            if crash_after(Step::IndexStaged) {
                staged.crashed = true;
                return Err(Crash.into());
            }
            // 4: under the writers' lock and the chat's cold lock, only for the segment as it
            // was read.
            let committed = {
                let _writers = self.lock_writers();
                let _cold = self.cold.lock(id);
                let (now, cut_pending, _) = self.listed_files(id)?;
                let newest = now.last().map_or(0, |(i, _)| *i);
                let unchanged = !cut_pending
                    && !crate::home_fs::try_exists_nofollow(self.cold_path(id))?
                    && index < newest
                    && now.iter().any(|(i, p)| *i == index && *p == src)
                    && crate::home_fs::symlink_metadata(&src)
                        .is_ok_and(|m| m.len() == len && file_of(&m) == file);
                if unchanged {
                    crate::home_fs::rename(&idx_tmp, &idx)?;
                    // The commit point: the index is on the disk before the segment goes.
                    sync_directory(&events)?;
                    #[cfg(test)]
                    if crash_after(Step::Committed) {
                        staged.crashed = true;
                        return Err(Crash.into());
                    }
                    crate::home_fs::remove_file(&src)?;
                }
                unchanged
            };
            if !committed {
                let _ = crate::home_fs::remove_file(&idx_tmp);
                let _ = crate::home_fs::remove_file(&dst);
                return Ok(moved);
            }
            #[cfg(test)]
            if crash_after(Step::Removed) {
                staged.crashed = true;
                return Err(Crash.into());
            }
            sync_directory(&events)?;
            if let Some(held) = held {
                self.carry_copy_cold(id, index, &held, (len, file), &cold_stamp);
            }
            moved.segments += 1;
            moved.raw += raw_len;
            moved.comp += comp_len;
            tracing::info!(
                session = %id,
                index,
                raw = raw_len,
                comp = comp_len,
                ms,
                "a sealed log segment went cold"
            );
            if let Some(s) = staged.segments.get(at) {
                keep_for_bench(&session, index, &s.doc);
            }
        }
        Ok(moved)
    }

    /// The copy of the kinds (`store/kind_index.rs`) of segment `index`, which `held` was until
    /// it went cold, keyed again by the cold segment's bytes (`cold`), whose bytes are the
    /// segment's (the stage checked them against its SHA-256 and the commit that the segment
    /// was unchanged since). Without it the first read back over the chat's history after a
    /// move decoded every cold segment to make the copy again. Nothing when `held` is not the
    /// file the commit checked or its copy is not whole: the first read makes one then.
    fn carry_copy_cold(
        &self,
        id: &str,
        index: u32,
        held: &File,
        (len, file): (u64, (u64, u64)),
        cold: &super::kind_index::Stamp,
    ) {
        let Ok(meta) = held.metadata() else { return };
        if meta.len() != len || file_of(&meta) != file {
            return;
        }
        let Ok(stamp) = super::kind_index::Stamp::of(held) else { return };
        let Some(copy) = self.read_kind_index(id, index, &stamp) else { return };
        if let Err(e) = self.write_kind_index(id, index, cold, copy.len, copy.parsed, &copy.lines) {
            tracing::debug!(session = %id, segment = index, "carrying a cold segment's kind copy failed: {e}");
        }
    }

    /// Finishes what a crash left of a move (module docs), then compresses the plain kind copies
    /// of its cold segments, a bounded number each time (`store/kind_index_sealed.rs`). Nothing
    /// for a chat with no `cold-segments/`. Refused once the store is sealed.
    pub(super) fn settle_cold_segments(&self, id: &str) -> Result<()> {
        self.settle_cold_files(id)?;
        if crate::home_fs::try_exists_nofollow(self.dir(id).join(COLD_DIR))?
            && let Err(e) = self.seal_cold_copies(id, super::kind_index::SEAL_PER_PASS)
        {
            tracing::debug!(session = %id, "compressing cold segments' kind copies failed: {e:#}");
        }
        Ok(())
    }

    /// [`Self::settle_cold_segments`] of the archives, indexes and segments.
    fn settle_cold_files(&self, id: &str) -> Result<()> {
        plain_chat_id(id)?;
        let session = self.dir(id);
        let cold_dir = session.join(COLD_DIR);
        if !crate::home_fs::try_exists_nofollow(&cold_dir)? {
            return Ok(());
        }
        let _sealed = self.unsealed(id)?;
        // From the listing through every removal: a warm, a move's commit, a whole-chat archive
        // or a rehydrate of this chat changes nothing it decides by meanwhile (#43562 review F1,
        // P2-F1, P3-F2).
        let _cold = self.cold.lock(id);
        let entries = match crate::home_fs::read_dir(&cold_dir) {
            Ok(entries) => entries,
            Err(e) if is_not_found(&e) => return Ok(()),
            Err(e) => return Err(e.into()),
        };
        // A chat archived whole (`store/cold.rs`) holds every segment's bytes in `cold.zst`; what
        // a crash left of its `cold-segments/` is settled once its log is back.
        if self.is_cold(id) {
            return Ok(());
        }
        let events = session.join("events");
        let mut changed = (false, false);
        // Temporary files of another store are a crash's leftovers; this store's own are a move's
        // or a warm's that is under way (`cmux chats warm` runs beside the worker), and stay. A
        // sealed store, whose home the next daemon may own, removes none.
        let own = format!(".tmp-{}-", self.cold_tag);
        let stale_tmp = |name: &str| name.contains(".tmp-") && !name.contains(own.as_str());
        for entry in crate::home_fs::read_dir(&events).unwrap_or_default() {
            let name = entry.name.to_string_lossy();
            if name.contains(IDX_SUFFIX) && stale_tmp(name.as_ref()) {
                let _ = crate::home_fs::remove_file(events.join(&entry.name));
                changed.0 = true;
            }
        }
        for entry in entries {
            let name = entry.name.to_string_lossy().into_owned();
            let path = cold_dir.join(&entry.name);
            if stale_tmp(name.as_str()) {
                let _ = crate::home_fs::remove_file(&path);
                changed.1 = true;
                continue;
            }
            let Some(index) = name.strip_suffix(".zst").and_then(|s| s.parse::<u32>().ok()) else {
                continue;
            };
            let src = ndjson_path(&session, index);
            let has_src = crate::home_fs::try_exists_nofollow(&src)?;
            let idx = idx_path(&session, index);
            if !crate::home_fs::try_exists_nofollow(&idx)? {
                if has_src {
                    // Never committed: the segment is the log.
                    crate::home_fs::remove_file(&path)?;
                    changed.1 = true;
                } else {
                    // No index and no segment: kept, never read, never removed.
                    let aside = cold_dir.join(format!("{name}.orphan-{}", now_ms()));
                    tracing::warn!(session = %id, "a cold segment with no index and no segment is kept as {}", aside.display());
                    crate::home_fs::rename(&path, &aside)?;
                    changed.1 = true;
                }
                continue;
            }
            if !has_src {
                continue;
            }
            // A crash between the commit and the segment's removal: both must read to the index.
            let archive = read_index(&session, index).and_then(|doc| {
                archive_holds(&path, &doc)?;
                Ok(doc)
            });
            match archive {
                Ok(doc) => {
                    let (sha, len) = file_hash(&src)?;
                    if sha == doc.sha256 && len == doc.raw_len {
                        #[cfg(test)]
                        super::log_sync::hold(&HOLD_SETTLE_BEFORE_REMOVE);
                        crate::home_fs::remove_file(&src)?;
                    } else if index == 0 {
                        // `000000` written again (`supersede_history`): the rewrite is the log.
                        let at = now_ms();
                        crate::home_fs::rename(
                            &idx,
                            events.join(format!("{index:06}{IDX_SUFFIX}.superseded-{at}")),
                        )?;
                        crate::home_fs::rename(
                            &path,
                            cold_dir.join(format!("{name}.superseded-{at}")),
                        )?;
                        changed.1 = true;
                    } else {
                        let aside = events.join(format!("{index:06}.ndjson.orphan-{}", now_ms()));
                        tracing::warn!(session = %id, index, "a segment beside its committed archive reads differently: kept as {}", aside.display());
                        crate::home_fs::rename(&src, &aside)?;
                    }
                    changed.0 = true;
                }
                Err(e) => {
                    // The segment is the log; the damaged archive and its index go aside, and a
                    // later pass moves the segment again.
                    let at = now_ms();
                    tracing::warn!(session = %id, index, "a cold segment does not read back ({e:#}): its segment stays the log");
                    crate::home_fs::rename(
                        &idx,
                        events.join(format!("{index:06}{IDX_SUFFIX}.damaged-{at}")),
                    )?;
                    crate::home_fs::rename(&path, cold_dir.join(format!("{name}.damaged-{at}")))?;
                    changed = (true, true);
                }
            }
        }
        if changed.0 {
            sync_directory(&events)?;
        }
        if changed.1 {
            sync_directory(&cold_dir)?;
        }
        Ok(())
    }

    /// Brings every cold segment of `id` back to a plain `.ndjson` (`cmux chats warm`), oldest
    /// first, each its own commit; the reverse of a move, with the same care:
    /// 1. the archive is decoded into a temporary file beside the index, checked against the
    ///    index's length and SHA-256, and synced (no lock held);
    /// 2. under the writers' lock, and only while the index is there and no `.ndjson` is: the
    ///    file is renamed to `NNNNNN.ndjson` and `events/` synced. The listing reads the
    ///    `.ndjson` from here on, and a crash here leaves the state a move's crash after its
    ///    commit leaves, which a settle finishes losslessly (the segment goes cold again; a
    ///    second warm brings it back);
    /// 3. the index is removed and `events/` synced (the commit point): a crash after it leaves an
    ///    archive with no index beside its segment, which a settle removes;
    /// 4. the archive is removed and `cold-segments/` synced.
    ///
    /// A segment whose archive does not decode to its index, or whose write fails (a full disk),
    /// stays cold as it was and is named in [`ColdWarmed::left`]; the others go on. Refused once
    /// the store is sealed.
    pub(super) fn warm_cold_segments(&self, id: &str) -> Result<ColdWarmed> {
        plain_chat_id(id)?;
        let mut warmed = ColdWarmed::default();
        if self.is_cold(id) {
            warmed.archived_whole = true;
            return Ok(warmed);
        }
        self.settle_cold_segments(id)?;
        let session = self.dir(id);
        let events = session.join("events");
        let cold_dir = session.join(COLD_DIR);
        let (segments, _, _) = self.listed_files(id)?;
        for (index, path) in segments {
            if !is_cold(&path) {
                continue;
            }
            let _sealed = self.unsealed(id)?;
            let (tmp, doc) = match write_warm(&session, index, &self.cold_tag) {
                Ok(written) => written,
                Err(e) if e.is::<Crash>() => return Err(e),
                Err(e) => {
                    tracing::warn!(session = %id, index, "a cold segment stays cold: {e:#}");
                    warmed.left.push((index, format!("{e:#}")));
                    continue;
                }
            };
            let idx = idx_path(&session, index);
            let src = ndjson_path(&session, index);
            {
                // The chat's cold lock from the check through the archive's removal: a settle
                // between the rename and the index's removal would take the `.ndjson` for a
                // crash's leftover beside its committed archive and remove it, and the warm then
                // the index and the archive (#43562 review F1).
                let _writers = self.lock_writers();
                let _cold = self.cold.lock(id);
                let placeable = crate::home_fs::try_exists_nofollow(&idx)?
                    && !crate::home_fs::try_exists_nofollow(&src)?;
                if !placeable {
                    let _ = crate::home_fs::remove_file(&tmp);
                    continue;
                }
                crate::home_fs::rename(&tmp, &src)?;
                sync_directory(&events)?;
                #[cfg(test)]
                if crash_after(Step::WarmPlaced) {
                    return Err(Crash.into());
                }
                #[cfg(test)]
                super::log_sync::hold(&HOLD_WARM_PLACED);
                crate::home_fs::remove_file(&idx)?;
                // The commit point: the segment is plain from here on.
                sync_directory(&events)?;
                #[cfg(test)]
                if crash_after(Step::WarmCommitted) {
                    return Err(Crash.into());
                }
                crate::home_fs::remove_file(zst_path(&session, index))?;
                sync_directory(&cold_dir)?;
            }
            warmed.segments += 1;
            warmed.raw += doc.raw_len;
            warmed.comp += doc.comp_len;
            tracing::info!(session = %id, index, raw = doc.raw_len, "a cold log segment is plain again");
        }
        // An empty `cold-segments/` goes; one that still holds an archive (left cold, or set
        // aside by a settle) stays.
        if crate::home_fs::read_dir(&cold_dir).is_ok_and(|entries| entries.is_empty()) {
            let _ = crate::home_fs::remove_dir(&cold_dir);
        }
        // Blobs only the warmed segments named go once they are past their grace.
        if let Err(e) = blobs::sweep(&session) {
            tracing::warn!(session = %id, "sweeping cold blobs: {e:#}");
        }
        Ok(warmed)
    }

    /// Calls the seal hook (`append_line`, as a segment rolls over).
    pub(super) fn note_sealed(&self, id: &str) {
        if let Some(hook) = self.seal_hook.get() {
            hook(id);
        }
    }
}

/// [`Store::on_segment_sealed`]'s hook.
pub type SealHook = std::sync::Arc<dyn Fn(&str) + Send + Sync>;

/// `ACPMUX_COLD_SEGMENTS_KEEP=<dir>` (`scripts/measure/chat-cold-segments.py`'s equality check
/// only): a raw copy of each segment moved, decoded from its archive, goes there. It only ever
/// keeps more.
fn keep_for_bench(session: &Path, index: u32, doc: &Index) {
    let Some(keep) = std::env::var_os("ACPMUX_COLD_SEGMENTS_KEEP") else { return };
    let kept = (|| -> Result<()> {
        let dir = Path::new(&keep).join(session.file_name().unwrap_or_default());
        crate::home_fs::create_dirs(&dir)?;
        let mut file = crate::config::private_state_file(&zst_path(session, index))?;
        let (mut decoder, mut bytes) =
            (ChunkDecoder::new(&file, doc.blob_dir(session))?, Vec::with_capacity(CHUNK_RAW));
        let mut out = crate::home_fs::create_file(dir.join(format!("{index:06}.ndjson")))?;
        for chunk in &doc.chunks {
            decoder.decode_into(&mut file, chunk, &mut bytes)?;
            out.write_all(&bytes)?;
        }
        Ok(())
    })();
    if let Err(e) = kept {
        tracing::warn!("ACPMUX_COLD_SEGMENTS_KEEP: {e:#}");
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "cold_segments_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_rest))]
#[path = "cold_segments_race_tests.rs"]
mod race_tests;
