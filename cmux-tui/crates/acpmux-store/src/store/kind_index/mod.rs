//! A log segment's records of the kinds a chat's log load reads, kept beside the log.
//!
//! A restored chat's first open waits for its log load (`hub/log_load.rs`), and the load scans the
//! whole log for its queue, turn, branch and agent pair records (`restore_queue`,
//! `mark_unknown_outcome`): a 102 MB Codex log read 307 MB before its open page (`cold_open_perf`,
//! 2026-10-30). Those records are few. A segment is only ever appended to, or replaced whole by a
//! rename (a retention rewrite, `store/compact.rs`). So a scan for [`INDEXED_KINDS`]
//! ([`LocalStore::scan_kinds`]) copies a segment's records of those kinds, as written, to
//! `<session>/events-index/NNNNNN.ndjson`, with the file they came from (device, inode, birth) and
//! how many of its bytes they cover; a later scan reads the copy, then the segment past those
//! bytes only.
//!
//! A copy whose file is gone (replaced, or another log's after a move) or shorter than it covers
//! is read past and made again. A new copy is written whole under a temporary name and renamed
//! into place, so a crash leaves the old copy or none. A scan that read at least [`COPY_AFTER`]
//! bytes past a copy it took adds only the lines it read to it: the new lines go at the end of
//! the copy's lines, then its fixed-width header ([`HEADER_WIDTH`]) is written again in place. A
//! crash between the two leaves the old header, which covers the old lines only (the bytes past
//! them are read past, and the next addition cuts them off); a torn header or a lost line fails
//! the copy's seal, so the copy is read past and made again, never read wrong. So each indexed
//! line is written to its copy once, not once per [`COPY_AFTER`] bytes of log: a chat whose
//! prompts were megabytes each rewrote its whole copy, every prompt in it, on every scan
//! (cmuxterm-hq#9263: `logged_inbox_answer` → `scan_kinds`, 131 of 757 samples of 549 GB of
//! writes in a day). The append path writes one copy per segment, of the segment a rotation just
//! filled (`store/segment_writer.rs`), so a chat never scanned still has a copy of every segment
//! but the open one; a chat's folder is deleted with its copies.
//!
//! A strict scan ([`Store::scan_kinds_strict`], the transfer authority's) fails on a line that
//! does not read, as one of the whole log would: a copy says whether every line it covers read,
//! and a strict scan takes no other.
//!
//! Two of a log load's reads still read the whole log, each only in a state a restart rarely
//! leaves: a subagent retry the saved meta marks open (`settle_subagent_retries`, whose
//! `subagent_state_update` records are an agent's own and many), and a turn cut with its host gone
//! (`log_restart_continuation`, which reads every record's head up to the cut turn).

use super::*;

#[path = "../kind_index_sealed.rs"]
mod sealed;
pub(super) use sealed::{SEAL_PER_PASS, open_copy};

/// The kinds a chat's log load reads (`hub/queue.rs` `QUEUE_KINDS`, `hub/inbox.rs` `INBOX_KINDS`
/// and `hub/transfer_authority.rs` `TRANSFER_KINDS`, which a test keeps within these, `hub/log_load.rs` `mark_unknown_outcome` and
/// `hub/message_events.rs`): a scan for these only reads the copies. A copy made for another list
/// is read past ([`Header::kinds`]).
pub const INDEXED_KINDS: &[&str] = &[
    "git",
    "queued",
    "transfer_out",
    "transfer_aborted",
    "imported",
    "transferred_in",
    "dequeued",
    "queue_removed",
    "user_message",
    "turn_started",
    "queue_updated",
    "queue_paused",
    "queue_resumed",
    "queue_order",
    // The owner's answer to a prompt that waits for them (`hub/queue_approve.rs`).
    "queue_approved",
    "queue_declined",
    "turn_result",
    "prompt_refused",
    "agent_pair_held",
    "agent_pair_released",
    "agent_pair_dropped",
    "agent_pair_paused",
    "agent_pair_resumed",
    // A log load's recovery of agent message projections (`hub/message_events.rs`), and the
    // projections' ids, read once per chat (`hub/mod.rs`).
    "forked",
    "_acpmux/message",
    // A log load's transfer authority (`hub/transfer_authority.rs`, a strict scan).
    "transferred",
    // A log load's restored inbox (`hub/inbox.rs` `restore_inbox`).
    "inbox",
    "inbox_triaged",
    "inbox_noticed",
    "inbox_returned",
    "inbox_answered",
    "inbox_read",
    "inbox_removed",
    // Reads that run per turn, per prompt or per open, each a few records a turn at most: a
    // chat of a million records answers them from the copies, not its log (Leo, 2026-11-06:
    // "we need to be able to work with a 1 million event chat ... it's not like you're reading
    // 1 million events on each turn"). A resent prompt's state (`hub/prompt_ledger.rs`), a
    // child's offer result at each of its turn ends (`hub/offer_results.rs`, `hub/offers.rs`),
    // a turn's stop fence (`hub/auto_resume.rs`), the secrets a machine_info call lists
    // (`hub/machine_info.rs`) and the team messages a chat sent or read (`hub/team_sent.rs`,
    // `hub/team_information.rs`).
    "turn_stop_requested",
    "session_offer",
    "session_offer_decision",
    "prompt_stop_requested",
    "auto_resume_scheduled",
    "secret_request",
    "secret_decision",
    "team_message",
    "team_message_consumed",
    "team_message_read",
    "team_work_received",
    "team_message_sent",
    // A chat's process table (`hub/processes.rs`), read on its first touch: the idle sweep's.
    "background_task_update",
    "process_update",
    "stopped",
    "exited",
    "host_started",
    "prompt_retracted", // A withdrawn prompt's end (`hub/withdraw.rs`).
    "steer_withdrawn",  // A withdrawn steer (`hub/steer_end.rs`).
    "turn_end",
    "turn_error",
    // A chat's thread owners, read by each surge triage pass (`hub/surge_triage.rs`).
    "inbox_subscription",
    // A recipient's grants of its threads to owners, read with them.
    "inbox_owner_grant",
    // A log load's rate-limit hold (`hub/rate_hold.rs` `restore_rate_hold`), read back to the
    // newest completed turn: a chat with none near its end read its whole log at every start.
    "rate_limit_held",
    "rate_limit_parked",
    "rate_limit_lifted",
    "rate_limit_unparked",
    // What an adoption fold (`hub/hosts/journal.rs` `Folds`) steps before the adopted host's
    // start: its `mux` kinds, a harness's task ends and starts and the subagents it names
    // ([`ADOPTION_KINDS`]). Lifecycle records, a few per subagent. Without them a chat with no
    // checkpoint yet read its whole log once more after each start's load: 1.08 GB of a 1 GB
    // god chat (`stress::god_chat`, nightly 46249700897).
    "remote_sandbox",
    "permission_request",
    "permission_decision",
    "permission_withdrawn",
    "permission_auto",
    "turn_control",
    "remote_floor_cancel",
    "claude.system.task_notification",
    "claude.system.task_started",
    "subagent_spawned",
    "subagent_state_update",
    "subagent_progress",
    "subagent_spawned.replay",
    "subagent_state_update.replay",
    "subagent_progress.replay",
];

/// The kinds an adoption fold steps while the host it adopts has not started yet and the log's
/// last turn is not open (`hub/hosts/journal.rs` `open_work_reads`, `seed_step`): every other
/// record it passes as it is, so the copies hold all it reads there ([`Store::scan_adoption_heads`]),
/// beside the tool calls that name a subagent ([`names_subagent`]).
pub const ADOPTION_KINDS: &[&str] = &[
    "host_started",
    "stopped",
    "exited",
    "turn_started",
    "turn_result",
    "remote_sandbox",
    "permission_request",
    "permission_decision",
    "permission_withdrawn",
    "permission_auto",
    "turn_control",
    "remote_floor_cancel",
    "claude.system.task_notification",
    "claude.system.task_started",
    "subagent_spawned",
    "subagent_state_update",
    "subagent_progress",
    "subagent_spawned.replay",
    "subagent_state_update.replay",
    "subagent_progress.replay",
];

/// A tool call line that names a subagent (`hub/work_below.rs` `names_subagents`, by the same
/// bytes): a copy holds it, though the copy holds no other tool call.
pub fn names_subagent(line: &[u8]) -> bool {
    record_kind(line).is_some_and(|kind| {
        matches!(
            kind,
            b"tool_call" | b"tool_call_update" | b"tool_call.replay" | b"tool_call_update.replay"
        )
    }) && super::line_names_subagent(line)
}

/// The folder of a chat's copies, beside its `events`.
pub const DIR: &str = "events-index";
const SCHEMA: &str = "acpmux.kind-index.v7";

/// A copy's first line, its header, padded with spaces to this many bytes and a newline, so an
/// addition writes it again in place ([`LocalStore::append_kind_index`]).
pub(super) const HEADER_WIDTH: usize = 512;

/// A scan that read this many bytes of a segment past its copy saves the copy again.
pub(super) const COPY_AFTER: u64 = 1 << 20;

/// The longest tail past a copy a page reads whole: past it the page seeks for its `before`
/// (`offset_of_seq`, whose probes read 8 KiB each down to a 64 KiB window), as the read back from
/// the end does.
const TAIL_SEEK_BYTES: u64 = 256 * 1024;

/// What a copy was read from: the segment file, and the bytes of it the copy covers.
#[derive(Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct Header {
    schema: String,
    dev: u64,
    ino: u64,
    /// When the file was made (ns since the epoch; 0 where the system does not say): an inode a
    /// later file reuses is not the same file.
    born_ns: u64,
    len: u64,
    /// [`INDEXED_KINDS`] when the copy was made: a copy holds no line of a kind added since.
    kinds: u64,
    /// Every line of the bytes it covers read as a record: a strict scan takes no other copy.
    parsed: bool,
    /// The copied lines' length and their FNV-1a hash, which an addition carries on from; `seal`,
    /// a hash of every other field: a damaged or cut copy is read past.
    lines_len: u64,
    lines_hash: u64,
    seal: u64,
    /// A compressed copy's chunk table, its length in bytes right after the header
    /// (`store/kind_index_sealed.rs`); none in a plain copy, whose header stays as it was.
    #[serde(default, skip_serializing_if = "is_zero")]
    table: u64,
}

fn is_zero(n: &u64) -> bool {
    *n == 0
}

impl Header {
    fn new(id: (u64, u64, u64), len: u64, parsed: bool, lines_len: u64, lines_hash: u64) -> Self {
        let kinds = kinds();
        Self {
            schema: SCHEMA.into(),
            dev: id.0,
            ino: id.1,
            born_ns: id.2,
            len,
            kinds,
            parsed,
            lines_len,
            lines_hash,
            seal: seal(id, len, kinds, parsed, lines_len, lines_hash),
            table: 0,
        }
    }

    /// The header line, padded to [`HEADER_WIDTH`]; None if it would not fit (it always does).
    fn line(&self) -> Option<Vec<u8>> {
        let mut out = serde_json::to_vec(self).ok()?;
        if out.len() >= HEADER_WIDTH {
            return None;
        }
        out.resize(HEADER_WIDTH - 1, b' ');
        out.push(b'\n');
        Some(out)
    }
}

/// The copy `copy` of a segment's kinds, written to `to` as the copy of `segment`, a file with the
/// same bytes the copy covers but another device or inode: a staged prefix that could not be
/// linked into the chat's folder (another file system) and was copied (`hub/transfer_precopy.rs`
/// `adopt_index`). A copy names its file by device, inode and birth, so the stage's did not pass
/// for the copied segment, and the move's first scan read the whole log again, inside its
/// freeze: 3.2 s of a 3.4 s freeze on 248 MB of log (2026-11-22,
/// `a_live_move_freezes_for_the_tail_only_over_a_slow_link`). The caller vouches that the bytes
/// are the same. False, and nothing written, when the copy is not whole or not of these kinds:
/// the first scan makes one then, as for any segment.
pub fn carry_copy(copy: &Path, segment: &Path, to: &Path) -> Result<bool> {
    use std::io::Read as _;
    let mut bytes = Vec::new();
    crate::config::private_state_file(copy)?.read_to_end(&mut bytes)?;
    let Some(end) = bytes.iter().position(|b| *b == b'\n') else { return Ok(false) };
    let Some(head) = bytes.get(..end) else { return Ok(false) };
    let Ok(header) = serde_json::from_slice::<Header>(head) else { return Ok(false) };
    let mut lines = if header.schema == sealed::SCHEMA_ZST {
        let Some(lines) = sealed::lines_of(&bytes, &header) else { return Ok(false) };
        lines
    } else {
        bytes.split_off(end.saturating_add(1))
    };
    lines.truncate(usize::try_from(header.lines_len)?);
    let file = (header.dev, header.ino, header.born_ns);
    let whole = lines.len() as u64 == header.lines_len
        && fnv_on(FNV_START, &lines) == header.lines_hash
        && seal(file, header.len, header.kinds, header.parsed, header.lines_len, header.lines_hash)
            == header.seal
        && lines.last().is_none_or(|b| *b == b'\n');
    let stamp = Stamp::of(&crate::config::private_state_file(segment)?)?;
    if !whole
        || (header.schema != SCHEMA && header.schema != sealed::SCHEMA_ZST)
        || header.kinds != kinds()
        || stamp.id.2 == 0
        || stamp.len < header.len
    {
        return Ok(false);
    }
    let carried =
        Header::new(stamp.id, header.len, header.parsed, header.lines_len, header.lines_hash);
    let mut out = carried.line().ok_or_else(|| anyhow::anyhow!("kind index header too long"))?;
    out.extend_from_slice(&lines);
    crate::config::write_atomic_unsynced(to, &out)?;
    Ok(true)
}

/// FNV-1a, 64 bits, of a copy's file, coverage, kinds and its lines' length and hash: stable
/// across builds, so a copy one daemon wrote checks in the next.
fn seal(
    id: (u64, u64, u64),
    len: u64,
    kinds: u64,
    parsed: bool,
    lines_len: u64,
    lines: u64,
) -> u64 {
    let fields = [id.0, id.1, id.2, len, kinds, u64::from(parsed), lines_len, lines];
    fnv(fields.iter().flat_map(|f| f.to_le_bytes()))
}

/// The FNV-1a offset basis: the hash of no bytes, which [`fnv_on`] carries on from.
const FNV_START: u64 = 0xcbf2_9ce4_8422_2325;

/// FNV-1a from `state` (a hash of the bytes before) over `bytes`.
fn fnv_on(state: u64, bytes: &[u8]) -> u64 {
    #[cfg(any(test, feature = "test-support"))]
    HASHED.with(|n| n.set(n.get() + bytes.len() as u64));
    bytes.iter().fold(state, |h, b| (h ^ u64::from(*b)).wrapping_mul(0x100_0000_01b3))
}

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Bytes this thread's copy reads and writes hashed ([`fnv_on`]).
    pub(super) static HASHED: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Bytes of copies this thread read ([`LocalStore::read_kind_index`]).
    pub(super) static COPY_BYTES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Copies of cold segments this thread writes plain, as a store did before they were kept
    /// compressed (`store/kind_index_sealed.rs`): an older store's folder, for a test.
    pub(super) static COLD_COPIES_PLAIN: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// The most copies [`Checked`] remembers; past it, it forgets them all (each is then hashed
/// whole once more).
const CHECKED_MAX: usize = 1 << 16;

/// What a copy file was when its lines last checked: its device, inode and birth, its length and
/// modify time, and the length and FNV-1a hash of the lines its header covered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Check {
    file: (u64, u64, u64),
    len: u64,
    mtime: Option<std::time::SystemTime>,
    pub(super) lines_len: u64,
    lines_hash: u64,
}

/// The copies a store's reads checked ([`LocalStore::read_kind_index`]), so a read hashes only
/// the lines added since. Each read hashed every line of the copy to check it: a prompt's resend
/// (`logged_inbox_answer`, `logged_prompt_records`) read every copy of a chat past the held heads
/// again, and `fnv_on` led the busiest worker threads of Leo's NIGHTLY daemon at 112% of a core
/// (f3b932edb979, 2026-11-23). A copy is only added to in place ([`LocalStore::append_kind_index`],
/// which leaves the lines before untouched) or written whole under a new inode, so the lines a
/// read checked stay as checked while the file is the same and no shorter: a later read hashes
/// the lines past them only, carried on from their hash. A file that is another (inode, birth),
/// shorter, or changed with no new bytes (modify time) is hashed whole, as is any copy whose
/// carried hash does not match.
#[derive(Default)]
pub(super) struct Checked {
    map: Mutex<HashMap<(String, u32), Check>>,
}

impl Checked {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<(String, u32), Check>> {
        self.map.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Whether `lines`, the lines a header of copy `index` of chat `id` covers, read from the copy
    /// file `now` (no `lines_len` set yet), hash to `want`: the lines past those of the last check
    /// of the same file only, else all of them.
    fn lines_match(&self, id: &str, index: u32, mut now: Check, lines: &[u8], want: u64) -> bool {
        let key = (id.to_owned(), index);
        let prior = self.lock().get(&key).copied();
        now.lines_len = lines.len() as u64;
        now.lines_hash = want;
        let carried = prior.filter(|c| {
            c.file == now.file
                && now.file.2 != 0
                && c.lines_len <= now.lines_len
                && (c.len < now.len || (c.len == now.len && c.mtime == now.mtime))
        });
        let matched = carried.is_some_and(|c| {
            usize::try_from(c.lines_len)
                .ok()
                .and_then(|from| lines.get(from..))
                .is_some_and(|added| fnv_on(c.lines_hash, added) == want)
        }) || fnv_on(FNV_START, lines) == want;
        let mut map = self.lock();
        if matched {
            if map.len() >= CHECKED_MAX && !map.contains_key(&key) {
                map.clear();
            }
            map.insert(key, now);
        } else {
            map.remove(&key);
        }
        matched
    }

    /// Whether copy `index` of chat `id` last checked as exactly `now`: the same file, length and
    /// modify time, its header's lines as long and hashing the same. Its lines are then the ones
    /// that checked, unread ([`LocalStore::kind_index_window`]).
    fn carried_exact(&self, id: &str, index: u32, now: Check) -> bool {
        now.file.2 != 0 && self.lock().get(&(id.to_owned(), index)).is_some_and(|c| *c == now)
    }

    /// Forgets chat `id`'s copies (its folder is gone).
    pub(super) fn forget(&self, id: &str) {
        self.lock().retain(|(chat, _), _| chat != id);
    }

    /// Copy `index` of chat `id` as its last check saw it.
    fn get(&self, id: &str, index: u32) -> Option<Check> {
        self.lock().get(&(id.to_owned(), index)).copied()
    }

    /// Copy `index` of chat `id` is `check`: this process just wrote it so.
    fn set(&self, id: &str, index: u32, check: Check) {
        let key = (id.to_owned(), index);
        let mut map = self.lock();
        if map.len() >= CHECKED_MAX && !map.contains_key(&key) {
            map.clear();
        }
        map.insert(key, check);
    }

    fn forget_segment(&self, id: &str, index: u32) {
        self.lock().remove(&(id.to_owned(), index));
    }
}

/// A copy as [`LocalStore::read_kind_index`] read it: its lines, the bytes of the segment they
/// cover, whether every line of those bytes read, and the lines' hash.
pub(super) struct Copied {
    pub(super) lines: Vec<u8>,
    pub(super) len: u64,
    pub(super) parsed: bool,
    pub(super) hash: u64,
}

/// A copy whose lines checked as they are now ([`LocalStore::kind_index_window`]): its file, open,
/// and where its lines are in it, `start..start + lines_len`; `len`: the bytes of the segment they
/// cover.
pub(super) struct Window {
    file: Source,
    start: u64,
    lines_len: u64,
    len: u64,
    /// Whether every line of the bytes it covers read ([`Copied::parsed`]).
    parsed: bool,
    /// The copy file as it checked, which its placed lines are of (`store/kind_lines.rs`).
    check: Check,
}

impl std::io::Read for Window {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.file.read(buf)?;
        #[cfg(any(test, feature = "test-support"))]
        COPY_BYTES.with(|c| c.set(c.get() + n as u64));
        Ok(n)
    }
}

impl std::io::Seek for Window {
    fn seek(&mut self, to: std::io::SeekFrom) -> std::io::Result<u64> {
        self.file.seek(to)
    }
}

/// What a [`Window`] reads: a plain copy's file, or a compressed copy's lines as if plain.
pub(super) enum Source {
    Plain(std::fs::File),
    Sealed(Box<sealed::Lines>),
}

impl std::io::Read for Source {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            Self::Plain(file) => file.read(buf),
            Self::Sealed(lines) => lines.read(buf),
        }
    }
}

impl std::io::Seek for Source {
    fn seek(&mut self, to: std::io::SeekFrom) -> std::io::Result<u64> {
        match self {
            Self::Plain(file) => file.seek(to),
            Self::Sealed(lines) => lines.seek(to),
        }
    }
}

/// A segment's copy as an indexed read back takes it ([`LocalStore::copy_for_read_back`]): read
/// whole and checked, or a window on lines that checked already.
enum ReadBack {
    Lines(Vec<u8>),
    Window(Window),
}

/// One addition to a copy at a time in this process: two scans of a chat that added at once
/// would each cut the other's lines (the seal would catch it, and the copy be made again).
static APPENDS: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// FNV-1a, 64 bits, of [`INDEXED_KINDS`].
fn kinds() -> u64 {
    fnv(INDEXED_KINDS.iter().flat_map(|k| k.bytes().chain([b'\n'])))
}

pub(super) fn fnv(bytes: impl Iterator<Item = u8>) -> u64 {
    bytes.fold(FNV_START, |h, b| (h ^ u64::from(b)).wrapping_mul(0x100_0000_01b3))
}

#[inline]
pub(super) fn fnv_update(mut h: u64, bytes: &[u8]) -> u64 {
    for &b in bytes {
        h = (h ^ u64::from(b)).wrapping_mul(0x100_0000_01b3);
    }
    h
}

/// What a copy is of: the segment file (its device, inode and birth time) and its length now.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) struct Stamp {
    pub(super) id: (u64, u64, u64),
    pub(super) len: u64,
}

impl Stamp {
    /// The open segment `file`'s, however its path changes meanwhile.
    pub(super) fn of(file: &std::fs::File) -> std::io::Result<Self> {
        let meta = file.metadata()?;
        Ok(Self { id: file_id(file, &meta), len: meta.len() })
    }

    /// An open segment's, local or cold ([`Self::cold`]).
    pub(super) fn of_segment(file: &super::cold_segments::SegmentFile) -> std::io::Result<Self> {
        match file {
            super::cold_segments::SegmentFile::Local(local) => Self::of(local),
            super::cold_segments::SegmentFile::Cold(cold) => Ok(Self::cold(cold.index())),
        }
    }

    /// A cold segment's, named by its bytes: the SHA-256 and raw length its index holds, which no
    /// file's device, inode and birth time can be ([`COLD_DEV`]). A cold segment is never written
    /// again (`store/cold_segments.rs`), so a copy of it stays good as long as the archive does.
    /// A cold segment had no copy: each read back over a chat's history (a log load's catch-up,
    /// rate hold and resume, back to a completed turn) decoded and read its every cold segment,
    /// about 1 GB of allocations on the first start after a 1 GB chat went cold, and its
    /// `restartPeakRss` 1.41x the 1 MB chat's (goal infinite-chats, 2026-11-26).
    pub(super) fn cold(index: &super::cold_segments::Index) -> Self {
        let word = |at: usize| {
            index
                .sha256
                .get(at..at.saturating_add(16))
                .and_then(|h| u64::from_str_radix(h, 16).ok())
                .unwrap_or(0)
        };
        Self { id: (COLD_DEV, word(0), word(16) | 1), len: index.raw_len }
    }
}

/// The device a cold segment's [`Stamp`] names: no file system's.
const COLD_DEV: u64 = u64::MAX;

/// The file's device, inode and birth time (ns since the epoch; 0 where the system does not say).
fn file_id(file: &std::fs::File, meta: &std::fs::Metadata) -> (u64, u64, u64) {
    let born = birth_ns(file).unwrap_or_else(|| {
        meta.created()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map_or(0, |d| u64::try_from(d.as_nanos()).unwrap_or(u64::MAX))
    });
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let _ = file;
        (meta.dev(), meta.ino(), born)
    }
    #[cfg(not(unix))]
    {
        let _ = (file, meta);
        (0, 0, born)
    }
}

/// The birth time Linux keeps for `file` ([`cmux_tui_platform::file_birth::birth_ns`]). Without
/// it every log load read and parsed whole logs: four passes over each live chat's log on a
/// restart, about 12 GB on a host with 3.1 GB of them. None: the kernel or file system keeps no
/// birth time (the copy then stays off, as before).
pub(super) fn birth_ns(file: &std::fs::File) -> Option<u64> {
    cmux_tui_platform::file_birth::birth_ns(file)
}

/// Whether a line belongs in a copy: its kind is indexed, or its head does not say (it is parsed
/// where it is read, as the segment's would be), or it is a tool call that names a subagent.
pub(super) fn indexed(line: &[u8]) -> bool {
    record_kind(line).is_none_or(|kind| INDEXED_KINDS.iter().any(|k| k.as_bytes() == kind))
        || names_subagent(line)
}

/// Debug builds only: `ACPMUX_TEST_SCAN_DELAY_MS` holds each log scan, as a slow disk or a long
/// log does (`tests/restart_reattach.rs`). Bounded; release builds have no seam.
pub(super) fn test_scan_delay() {
    #[cfg(debug_assertions)] // dev-nightly: debug-only test seam
    if let Some(ms) =
        std::env::var("ACPMUX_TEST_SCAN_DELAY_MS").ok().and_then(|v| v.parse::<u64>().ok())
    {
        std::thread::sleep(std::time::Duration::from_millis(ms.min(1_000)));
    }
}

/// One scan for `kinds`: whether it may take copies, and whether it is strict.
pub(super) struct Scan<'a> {
    pub(super) kinds: &'a [&'a str],
    pub(super) copied: bool,
    pub(super) strict: bool,
    /// A copy made by line heads alone, no line parsed ([`LocalStore::copy_for_read_back`]): it
    /// says its lines were not all read (`parsed` false), so a strict scan makes it again.
    pub(super) heads: bool,
    /// Take only a copy whose lines all read, as a strict scan does, without failing on a line
    /// that does not: a checked read back makes the copy a strict scan takes ([`ReadBackMode`]).
    pub(super) whole: bool,
    /// Visit the tool calls that name a subagent too ([`names_subagent`], an adoption fold's).
    pub(super) calls: bool,
}

/// How `scan_back_in` reads a segment back.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum ReadBackMode {
    /// From the segment's end (`scan_back`).
    Raw,
    /// From its copy, made by line heads where it has none ([`LocalStore::copy_for_read_back`]).
    Indexed,
    /// From its copy, made by reading every line where it has none or its copy is by heads: a
    /// log load's first read back (`Hub::catch_up_locked`) is followed by its strict scans
    /// (`restore_ownership_epoch_after`, `restore_transfer_authority_after`), which take no copy
    /// by heads. A heads copy at the load made each of them read the open segment whole again: a
    /// restart of a 20 MB chat read 2.7x a 2 MB one's bytes, past the 1.2x bound
    /// (`stress::god_chat`, CI run 46117643851).
    Checked,
}

impl Scan<'_> {
    /// Visits `line` when it is a record of a wanted kind; false when `visit` stops the scan. A
    /// line that does not read is skipped, or in a strict scan an error.
    fn line(
        &self,
        path: &Path,
        line: &[u8],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<bool> {
        let call = self.calls && names_subagent(line);
        if line.iter().all(u8::is_ascii_whitespace)
            || (!call
                && record_kind(line)
                    .is_some_and(|kind| !self.kinds.iter().any(|k| k.as_bytes() == kind)))
        {
            return Ok(true);
        }
        let Some(rec) = blob_offload::parse_kind_scan_line(path, line, self.strict)? else {
            return Ok(true);
        };
        Ok(!(call || self.kinds.contains(&rec.kind.as_str())) || visit(rec))
    }
}

mod local;

#[cfg(test)]
#[path = "../kind_index_tests.rs"]
mod tests;
