//! `projection-v1`: a folder of the person's Mac projected onto this Cloud machine (RFD 0007,
//! `cmux-projection`). The Mac sends a stat-only manifest; this daemon mounts it (FUSE, Linux)
//! at the chat's folder, answers every `stat` and listing from it, fetches a file's bytes from the
//! Mac on first read, and keeps everything written there on this machine's disk.
//!
//! Wire: a link dial whose first line is
//! `{"id", "cmd": "projection.serve", "name", "at", "manifest_bytes"}` is followed by that many
//! bytes of the encoded manifest (none to attach again to the projection `name` already mounted).
//! The daemon mounts it at `at` (a folder below the machine's file roots, empty or missing),
//! answers one line, `{"id", "ok": true, "data": {"at", "entries", "files", "bytes", "mount_ms"}}`
//! or `{"id", "ok": false, "error", "error_code"}`, and from then on the dial carries the
//! projection's asks and the Mac's answers (`cmux_projection::wire`) until the Mac closes it.
//! The mount stays when the dial ends; reads wait a few seconds for the Mac's next dial, then fail
//! with "Host is down". The agent sessions working in the folder are told once per away episode
//! (`cmux_projection::away`), in a notice naming the folder and the reads that failed
//! ([`away_notice`]); the Mac's next dial ends the episode.
//!
//! Bring Back (`cmux_projection::way_back`) reads what the agent changed with three more dials,
//! each one request and its answer, by projection `name`, mounted or not (the state folder
//! outlives the mount and a daemon restart):
//! - `{"id", "cmd": "projection.layer", "name", "prune"?}`: answered `{"id", "ok": true, "data": {"bytes",
//!   "upper", "whiteouts", "mark"}}`, then that many bytes of the encoded
//!   `cmux_projection::layer::Layer`. `mark` is the upper layer as it was when it was read
//!   (`cmux_projection::state::mark`);
//! - `{"id", "cmd": "projection.files", "name", "paths_bytes"}`, then that many bytes of upper
//!   paths, one per line: answered `{"id", "ok": true, "data": {}}`, then each file as
//!   `cmux_projection::layer::send_files` writes it;
//! - `{"id", "cmd": "projection.brought_back", "name", "mark"}`, once the Mac applied it all
//!   (RFD 0007: "brought back at the mark it read (`projection.brought_back`), and it is
//!   freed"): the record says so, the projection is unmounted and its state (upper layer,
//!   whiteouts, cache) deleted; `{"id", "ok": true, "data": {"freed_bytes", "dropped": true}}`.
//!   An upper layer written since `mark` stays whole: `projection.edited_since`;
//! - `{"id", "cmd": "projection.drop", "name"}`: the same with no mark (a Mac from before
//!   `projection.brought_back`); `{"id", "ok": true, "data": {"dropped"}}`.
//!
//! - `{"id", "cmd": "projection.unsynced", "name", "prune"?}`: one metadata walk of the upper
//!   layer, no bytes, for a "N files to bring back" line: `{"files", "bytes", "deleted"}`, what
//!   Bring Back would list (files and links) and its whiteouts. With `prune`, as
//!   `projection.layer` prunes, plus `"kept_on_machine": {"folders", "files", "bytes", "paths"}`
//!   (the first 256 folders): a caller whose manifest holds one of `paths` asks again without
//!   `prune`, as Bring Back does, so a committed `node_modules`'s edits are counted.
//!
//! Pinned folders (`cmux_projection::overlay::pin`, "available offline"), by projection `name`,
//! mounted here, each one request and its answer:
//! - `{"id", "cmd": "projection.pin", "name", "path"}`: `path` (relative to the projected folder,
//!   `""` for all of it) is recorded and every file under it fetched onto this machine's disk
//!   before the answer, `{"id", "ok": true, "data": {"path", "files", "bytes", "fetched_bytes",
//!   "failed", "first_error", "away", "pinned_bytes", "pins"}}`. With the Mac away the pin still
//!   holds (`"away": true`) and the next mount finishes it. A pin the disk cannot hold is refused
//!   first, `projection.no_space`; a path the folder lacks, `projection.not_found`;
//! - `{"id", "cmd": "projection.unpin", "name", "path"}`: its bytes go back to the cache, which
//!   may evict them: `{"path", "unpinned": true, "pinned_bytes", "pins"}`;
//! - `{"id", "cmd": "projection.pins", "name"}`: `{"pinned_bytes", "pins"}`.
//! - `{"id", "cmd": "projection.warm", "name", "paths"}`: the files at or under `paths` (in order,
//!   at most [`WARM_MAX_FILES`] files and [`WARM_MAX_BYTES`] bytes) fetched into the cache like a
//!   read's, before the answer: nothing pinned, recorded or shown in `pins`. The Mac sends its
//!   predicted hot set (instruction files, its changed and newest files) once the folder is
//!   mounted, so the agent's first reads find their bytes here. `{"files", "bytes",
//!   "fetched_bytes", "failed", "first_error", "away"}`. A daemon older than this answers it
//!   unknown, and the Mac lets it go.
//! - `{"id", "cmd": "projection.sync_status", "name", "paths"?}`: see `projection_sync_status.rs`.
//!
//! `pins` is one `{"path", "files", "bytes", "local_bytes", "present", "complete"}` per pin, and
//! `pinned_bytes` the bytes kept on disk for them; a mount's answer carries both too.
//!
//! When a folder is removed from its chat (live, even mid-turn: Leo, 2026-11-25, "we'll also
//! presumably want to deal with various cases of like them maybe adding/removing folders and files
//! per chat?"), `{"id", "cmd": "projection.detach", "name", "chat"?}` seals the mount at once
//! (every change from then on answers `EROFS`; reads still answer, so a tool mid-read finishes),
//! detaches it from the folder tree lazily (a file the agent holds open stays readable until it
//! closes it) and removes the empty mount point (a later write there fails `ENOENT` instead of
//! landing outside every projection), and records it detached (`cmux_projection::state::Detached`). Its upper layer
//! keeps edits and deletions for Bring Back or Discard (`projection.drop`). The reaper
//! can reclaim an empty detached layer once the chat is archived or the orphan grace expires. The agents working there, and chat `chat`, are told once.
//! `{"detached": true, "was_mounted", "mark"}`; serving the name again (the folder added back)
//! clears the record's detach.
//!
//! When a chat is archived or deleted, `{"id", "cmd": "projection.release", "name", "why":
//! "archived" | "deleted"}` ends its projection, deletes its state and its empty mount point:
//! `{"freed_bytes", "dropped": true}`. The reaper ([`start_reaper`]) frees the rest on its own,
//! at the daemon's start and every [`REAP_EVERY`]: it reads this machine's chats from acpmux and
//! runs one bounded `cmux_projection::reap::pass` over the projections (archived chats, Bring
//! Back's leftovers, orphans past their grace), and logs each with the bytes it freed.
//!
//! `projection-extend-v1` (the Mac sends a small head manifest first and the whole folder's after
//! it, so the chat starts before the whole folder is listed):
//! - a `projection.serve` line with `"head": true` that mounts a new manifest also takes the
//!   folder's sync barrier (`cmux_git::sync_barrier`) and marks its head in place, so an agent
//!   that may start at the head does, and its tools wait for the rest;
//! - a `projection.serve` line for the mounted `name` with `"extend": true` and the full
//!   manifest's bytes swaps the mount's manifest in place (no remount: the kernel's numbers, the
//!   open files, the upper layer and the cache stay) and marks the barrier ready. The full
//!   manifest must hold every mounted path as the same kind of entry, else the dial is refused
//!   with `projection.extend_not_superset` and the mount stays as it was; a second extend with
//!   another manifest is `projection.extend_done`. The answer is `{"at", "extended": true,
//!   "entries", "files", "bytes", "added", "extend_ms"}`; the dial then carries the asks as any
//!   other, now by the full manifest's entry indices, while a stream still open from before the
//!   extend goes on speaking the head's. A dial with neither flag acts as before.
//!
//! `projection-head-only-v1` (the whole folder never comes): a head mount whose extend cannot
//! come (the Mac's listing failed, the machine refused it, or the Mac gave up) ends at its head
//! instead of holding the folder's sync barrier for good, where every tool waited 30 s and was
//! refused "Repository sync is not ready":
//! - `{"id", "cmd": "projection.head_only", "name", "reason"}` from the Mac marks the barrier
//!   ready with only the head (`cmux_git::sync_barrier::Sync::complete_partial`, `reason` as its
//!   note), and the agents working in the folder are told once what is missing
//!   ([`head_only_notice`]): `{"id", "ok": true, "data": {"ended"}}` (`false`: no head was held);
//! - a head mount with no Mac dial attached for [`HEAD_ALONE_GRACE`] (the Mac quit or went away
//!   before its extend; an extend still on its way attaches first) ends the same way on its own;
//! - an extend that comes after either still mounts the whole folder and takes the note away.
//!
//! Served where `fs-v1` is (a Cloud host), on Linux; anywhere else a dial is answered
//! `projection.unavailable`.
//!
//! A dial whose line says `"lines": true` sends every byte after that line, and gets every byte
//! after its answer, as text lines instead ([`LineReader`], [`LineWriter`]): the Cloud carrier
//! carries a dial as a `mux-control` stream, which moves whole lines only.
//!
//! Wire 2 (RFD 0065, "Projection answers compressed and binary"; negotiated on the dial, no
//! capability): a `projection.serve` line with `"wire": 2` says the Mac reads binary lines and
//! packed answers. This daemon then answers with `"wire": 2` in its data, writes binary lines
//! ([`LineWriter::binary`]: the raw bytes with only a newline and the escape byte escaped, not
//! base64's +33%), and takes the Mac's packed answers (`cmux_projection::wire::OK_ZSTD`, zstd
//! level 3 per file where it shrinks). The Mac packs and writes binary only once the answer says
//! `"wire": 2`, so with either side older than this the dial keeps base64 lines and plain
//! answers. A [`LineReader`] takes either kind of line.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

#[cfg(target_os = "linux")]
use cmux_git::sync_barrier::Sync as BarrierSync;

use serde::Deserialize;
use serde_json::{Value, json};

/// The capability that carries `projection.serve`.
pub const PROJECTION_CAPABILITY: &str = "projection-v1";
/// The capability that carries `"head"` and `"extend"` on `projection.serve`.
pub const PROJECTION_EXTEND_CAPABILITY: &str = "projection-extend-v1";
/// The capability that carries [`HEAD_ONLY`] (module docs).
pub const PROJECTION_HEAD_ONLY_CAPABILITY: &str = "projection-head-only-v1";
/// The wire version a `projection.serve` line and its answer name for binary lines and packed
/// answers (module docs).
pub const WIRE: u32 = 2;
/// The one op: a dial that serves a projection.
pub const SERVE: &str = "projection.serve";
/// Bring Back's dials (module docs).
pub const LAYER: &str = "projection.layer";
pub const FILES: &str = "projection.files";
pub const DROP: &str = "projection.drop";
/// Bring Back carried the upper layer, as it was at a mark, to the Mac: free it.
pub const BROUGHT_BACK: &str = "projection.brought_back";
/// The chat is archived or deleted: free its projection.
pub const RELEASE: &str = "projection.release";
/// The folder was removed from its chat: seal and unmount it, keep its edits (module docs).
pub const DETACH: &str = "projection.detach";
/// Pinned folders' dials (module docs).
pub const PIN: &str = "projection.pin";
pub const UNPIN: &str = "projection.unpin";
pub const PINS: &str = "projection.pins";
/// The Mac's predicted hot set, fetched into the cache (module docs).
pub const WARM: &str = "projection.warm";
/// The most files one [`WARM`] fetches.
pub const WARM_MAX_FILES: usize = 256;
/// The most bytes one [`WARM`] fetches.
pub const WARM_MAX_BYTES: u64 = 32 * 1024 * 1024;
/// What the agent changed that Bring Back would carry, and what stays on the machine, as counts
/// (module docs).
pub const UNSYNCED: &str = "projection.unsynced";
/// How much of the folder this machine holds (module docs).
pub const SYNC_STATUS: &str = "projection.sync_status";
/// The whole folder will not come: a head mount ends at its head (module docs).
pub const HEAD_ONLY: &str = "projection.head_only";
/// How long a head mount waits with no Mac dial attached before it ends at its head (module docs).
/// Past the Mac's listing of a large folder (about 45 s for 2.4 million entries) and its extend's
/// first retries, so a Mac still on its way is never cut short.
pub const HEAD_ALONE_GRACE: std::time::Duration = std::time::Duration::from_secs(3 * 60);
#[path = "projection_bulk.rs"]
mod bulk;
#[cfg_attr(not(target_os = "linux"), allow(unused_imports))]
use bulk::bulk_copy_enabled;
#[cfg(test)]
use bulk::bulk_copy_line;
#[cfg(target_os = "linux")]
use bulk::spawn_bulk_copy;
#[path = "projection_sync_status.rs"]
mod sync_status;
/// How long after the daemon starts the first reaper pass runs (acpmux starts beside it).
const REAP_FIRST_AFTER: std::time::Duration = std::time::Duration::from_secs(60);
/// How often the reaper runs.
pub const REAP_EVERY: std::time::Duration = std::time::Duration::from_secs(30 * 60);
/// The most one reaper pass waits for the chat list.
const CHATS_WITHIN: std::time::Duration = std::time::Duration::from_secs(20);
/// The most bytes of paths a `projection.files` dial may send.
const MAX_PATHS_BYTES: u64 = 256 * 1024 * 1024;
/// The largest encoded manifest a dial may send (a 1.1 M-entry folder encodes to 14 MB).
const MAX_MANIFEST_BYTES: u64 = 512 * 1024 * 1024;

#[derive(Deserialize)]
struct ServeLine {
    cmd: String,
    name: String,
    at: String,
    #[serde(default)]
    manifest_bytes: u64,
    /// A running server reconnecting, including when it resends its entire manifest.
    #[serde(default)]
    redial: bool,
    /// The bytes after this line, both ways, travel as [`LineWriter`] lines.
    #[serde(default)]
    lines: bool,
    /// [`WIRE`] or more: the Mac reads binary lines and packed answers (module docs).
    #[serde(default)]
    wire: u32,
    /// With no manifest bytes and no mount of this name: the stored revision to mount instead
    /// (RFD 0007, open question 3). The Mac sends this on a resume, so the listing comes from the
    /// store and not over its uplink.
    #[serde(default)]
    revision: Option<RevisionRef>,
    /// `projection-extend-v1`: the manifest is a head, and the folder's sync barrier is held at
    /// its head until the extend.
    #[serde(default)]
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    head: bool,
    /// `projection-extend-v1`: the manifest is the whole folder's, for the mount of `name`.
    #[serde(default)]
    extend: bool,
    /// The folder on the Mac this projects, as that Mac names it. The mount table carries it
    /// ([`fsname_for`]), so the agent's `this_folder` tool can say which Mac folder it mirrors.
    #[serde(default)]
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    from: Option<String>,
    /// RFD 0211, read-only projection: mount with no upper layer, so every write in the folder
    /// answers `EROFS` and nothing the machine does is there to come back. The answer says
    /// `"read_only": true` once it is; a machine that answers without it ignored this field.
    #[serde(default)]
    read_only: bool,
}

/// A revision in the person's store, and the read grant to fetch it with.
#[derive(Deserialize)]
struct RevisionRef {
    root: String,
    origin: String,
    grant: String,
}

/// The manifest of `revision`, read from the store.
fn fetch_revision(revision: &RevisionRef) -> Result<cmux_projection::manifest::Manifest, Refusal> {
    let unavailable = |why: String| ("projection.revision_unavailable", why);
    let local = revision.origin.starts_with("http://127.0.0.1")
        || revision.origin.starts_with("http://localhost");
    if !revision.origin.starts_with("https://") && !local {
        return Err(unavailable("the store's origin is not https".into()));
    }
    let origin = revision.origin.clone();
    let grant = revision.grant.clone();
    let root = revision.root.clone();
    // Its own thread: the blocking HTTP client cannot run inside an async runtime.
    std::thread::scope(|scope| {
        scope
            .spawn(|| {
                let http = cmux_projection::peers::Http::new()?;
                let store = cmux_projection::revision::Store { origin, grant, http: &http };
                cmux_projection::revision::assemble(&root, &store)
            })
            .join()
    })
    .map_err(|_| unavailable("reading the revision panicked".into()))?
    .map_err(|error| unavailable(format!("{error:#}")))
}

/// The first byte of every [`LineWriter`] line: never a JSON value's first byte, so a carrier
/// that sorts lines by their JSON never reads one as a request or a reply.
const LINE_MARK: u8 = b'~';
/// The first byte of every binary [`LineWriter`] line: never a JSON value's first byte either.
const BINARY_MARK: u8 = b'!';
/// In a binary line, the byte that escapes the next: `\\` is itself and `\n` a newline.
const ESCAPE: u8 = b'\\';
/// The most bytes one [`LineWriter`] line carries (1.4 MB of text, or at most 2 MiB of escaped
/// binary, far below the carrier's 16 MiB line limit).
const LINE_BYTES: usize = 1024 * 1024;

/// Bytes written as lines: each `write` of up to [`LINE_BYTES`] becomes one line, `~` and its
/// base64, or with [`LineWriter::binary`] `!` and the bytes with each newline and [`ESCAPE`]
/// escaped (0.8% more on compressed bytes, against base64's 33%).
pub struct LineWriter<W: Write> {
    inner: W,
    binary: bool,
}

impl<W: Write> LineWriter<W> {
    pub fn new(inner: W) -> Self {
        Self { inner, binary: false }
    }

    /// A writer of binary lines, for a reader that said it takes them (`"wire": 2`).
    pub fn binary(inner: W) -> Self {
        Self { inner, binary: true }
    }
}

impl<W: Write> Write for LineWriter<W> {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        use base64::Engine as _;
        let chunk = bytes.get(..bytes.len().min(LINE_BYTES)).unwrap_or_default();
        if chunk.is_empty() {
            return Ok(0);
        }
        let mut line;
        if self.binary {
            line =
                Vec::with_capacity(chunk.len().saturating_add(chunk.len() >> 6).saturating_add(2));
            line.push(BINARY_MARK);
            for &byte in chunk {
                match byte {
                    b'\n' => line.extend_from_slice(&[ESCAPE, b'n']),
                    ESCAPE => line.extend_from_slice(&[ESCAPE, ESCAPE]),
                    byte => line.push(byte),
                }
            }
        } else {
            line = Vec::with_capacity(
                chunk.len().checked_div(3).unwrap_or(0).saturating_mul(4).saturating_add(6),
            );
            line.push(LINE_MARK);
            line.extend_from_slice(
                base64::engine::general_purpose::STANDARD.encode(chunk).as_bytes(),
            );
        }
        line.push(b'\n');
        self.inner.write_all(&line)?;
        Ok(chunk.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.inner.flush()
    }
}

/// The bytes of [`LineWriter`] lines read from `inner`.
pub struct LineReader<R: std::io::BufRead> {
    inner: R,
    decoded: Vec<u8>,
    at: usize,
}

impl<R: std::io::BufRead> LineReader<R> {
    pub fn new(inner: R) -> Self {
        Self { inner, decoded: Vec::new(), at: 0 }
    }
}

impl<R: std::io::BufRead> Read for LineReader<R> {
    fn read(&mut self, out: &mut [u8]) -> std::io::Result<usize> {
        use base64::Engine as _;
        while self.at >= self.decoded.len() {
            let mut line = Vec::new();
            if self.inner.read_until(b'\n', &mut line)? == 0 {
                return Ok(0);
            }
            if line.last() == Some(&b'\n') {
                line.pop();
            }
            self.decoded = match line.split_first() {
                Some((&LINE_MARK, text)) => base64::engine::general_purpose::STANDARD
                    .decode(text)
                    .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?,
                Some((&BINARY_MARK, escaped)) => unescape(escaped)?,
                _ => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "not a projection line",
                    ));
                }
            };
            self.at = 0;
        }
        let rest = self.decoded.get(self.at..).unwrap_or_default();
        let count = rest.len().min(out.len());
        out.get_mut(..count)
            .unwrap_or_default()
            .copy_from_slice(rest.get(..count).unwrap_or_default());
        self.at = self.at.saturating_add(count);
        Ok(count)
    }
}

/// The bytes of a binary line's `escaped` text (after its mark, before its newline).
fn unescape(escaped: &[u8]) -> std::io::Result<Vec<u8>> {
    let mut bytes = Vec::with_capacity(escaped.len());
    let mut rest = escaped.iter();
    while let Some(&byte) = rest.next() {
        bytes.push(if byte == ESCAPE {
            match rest.next() {
                Some(b'n') => b'\n',
                Some(&ESCAPE) => ESCAPE,
                _ => {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidData,
                        "a bad escape in a projection line",
                    ));
                }
            }
        } else {
            byte
        });
    }
    Ok(bytes)
}

/// Whether the dial line `first` asks for [`LineWriter`] lines.
fn wants_lines(first: &str) -> bool {
    serde_json::from_str::<ServeLine>(first).is_ok_and(|line| line.lines)
}

/// Whether the dial line `first` is a `projection.serve` whose Mac reads binary lines and packed
/// answers ([`WIRE`]).
fn wants_wire(first: &str) -> bool {
    serde_json::from_str::<ServeLine>(first)
        .is_ok_and(|line| line.cmd == SERVE && line.wire >= WIRE)
}

/// `projection.serve` (or one of Bring Back's dials) when `line` asks for it, exactly.
#[must_use]
pub fn frame_command(line: &str) -> Option<&'static str> {
    if !line.contains("projection.") {
        return None;
    }
    let value: Value = serde_json::from_str(line).ok()?;
    let object = value.as_object()?;
    if object.contains_key("protocol") {
        return None;
    }
    let cmd = object.get("cmd")?.as_str()?;
    [SERVE, LAYER, FILES, DROP, BROUGHT_BACK, RELEASE, DETACH, PIN, UNPIN, PINS, WARM, UNSYNCED]
        .into_iter()
        .chain([SYNC_STATUS, HEAD_ONLY])
        .find(|known| *known == cmd)
}

/// The capabilities to advertise: [`PROJECTION_CAPABILITY`] where a projection can mount (Linux,
/// with this daemon's file roots installed).
#[must_use]
pub fn advertised() -> Vec<&'static str> {
    if cfg!(target_os = "linux") && crate::fs_ops::installed().is_some() {
        vec![PROJECTION_CAPABILITY, PROJECTION_EXTEND_CAPABILITY, PROJECTION_HEAD_ONLY_CAPABILITY]
    } else {
        Vec::new()
    }
}

/// A projection this daemon has mounted.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
struct Projected {
    link: Arc<cmux_projection::link::Link>,
    /// What the manifest it mounted hashed to (a dial with another manifest remounts); after an
    /// extend, the full manifest's.
    digest: AtomicU64,
    at: PathBuf,
    /// Mounted with no upper layer ([`ServeLine::read_only`]).
    read_only: bool,
    /// What the mount serves: its pins are read and changed here.
    #[cfg(target_os = "linux")]
    overlay: Arc<cmux_projection::overlay::Overlay>,
    /// The full manifest's mapping once the mount was extended (the streams then speak its indices).
    #[cfg(target_os = "linux")]
    ext: Mutex<Option<Arc<cmux_projection::lower::Ext>>>,
    /// The folder's sync barrier, held at its head from a `"head": true` dial until the extend.
    #[cfg(target_os = "linux")]
    barrier: Mutex<Option<BarrierSync>>,
    #[cfg(target_os = "linux")]
    mounted: Mutex<Option<cmux_projection::mount::Mounted>>,
    /// Its away episodes: the agent is told once of each ([`away_notice`]).
    #[cfg(target_os = "linux")]
    away: Arc<cmux_projection::away::Away>,
}

impl Projected {
    /// The mapping a stream of this mount speaks through: the full manifest's once extended.
    fn ext(&self) -> Option<Arc<cmux_projection::lower::Ext>> {
        #[cfg(target_os = "linux")]
        {
            self.ext.lock().unwrap_or_else(PoisonError::into_inner).clone()
        }
        #[cfg(not(target_os = "linux"))]
        {
            None
        }
    }
}

fn projections() -> &'static Mutex<HashMap<String, Arc<Projected>>> {
    static PROJECTIONS: OnceLock<Mutex<HashMap<String, Arc<Projected>>>> = OnceLock::new();
    PROJECTIONS.get_or_init(Mutex::default)
}

/// An error answer's code and message.
type Refusal = (&'static str, String);

/// Serves one projection dial: `first` is its first line, `leftover` what was read after it.
/// `roots` are the folders a projection may mount below (the daemon's file roots). Returns when
/// the Mac closes the dial.
pub fn serve(stream: &UnixStream, first: &str, leftover: Vec<u8>, roots: &[PathBuf]) {
    let (Ok(reader), Ok(writer)) = (stream.try_clone(), stream.try_clone()) else { return };
    let _ = stream.set_read_timeout(None);
    let _ = stream.set_write_timeout(Some(std::time::Duration::from_secs(60)));
    serve_io(reader, writer, first, leftover, roots);
}

/// [`serve`] on a dial given as its two halves: what the Mac sends (after `first` and
/// `leftover`) and where its answers go. The Cloud carrier's dials arrive this way, as a line
/// connection of the local socket (server `fs_wire::serve_local_projection`).
pub fn serve_io(
    reader: impl Read,
    writer: impl Write + Send + 'static,
    first: &str,
    leftover: Vec<u8>,
    roots: &[PathBuf],
) {
    let reader = std::io::Cursor::new(leftover).chain(reader);
    if wants_lines(first) {
        let reader = LineReader::new(std::io::BufReader::with_capacity(256 * 1024, reader));
        if wants_wire(first) {
            serve_dial(reader, writer, first, roots, LineWriter::binary);
        } else {
            serve_dial(reader, writer, first, roots, LineWriter::new);
        }
    } else {
        serve_dial(reader, writer, first, roots, |writer| writer);
    }
}

/// Mounts (or attaches) and answers on `writer`, then serves the projection's asks with
/// `framed(writer)` until the Mac closes the dial.
fn serve_dial<R: Read, W: Write + Send + 'static, F: Write + Send + 'static>(
    mut reader: R,
    mut writer: W,
    first: &str,
    roots: &[PathBuf],
    framed: impl FnOnce(W) -> F,
) {
    let id = serde_json::from_str::<Value>(first)
        .ok()
        .and_then(|value| value.get("id").cloned())
        .unwrap_or(Value::Null);
    if let Some(cmd) = frame_command(first).filter(|cmd| *cmd != SERVE) {
        way_back(cmd, first, &id, &mut reader, writer, framed);
        return;
    }
    let projected = match attach(first, &mut reader, roots) {
        Ok((projected, mut data)) => {
            // The Mac packs its answers (and writes binary lines) once it reads this.
            if wants_wire(first)
                && let Some(object) = data.as_object_mut()
            {
                object.insert("wire".into(), json!(WIRE));
            }
            if send_line(&mut writer, &json!({"id": id, "ok": true, "data": data})).is_err() {
                return;
            }
            projected
        }
        Err((code, message)) => {
            let _ = send_line(
                &mut writer,
                &json!({"id": id, "ok": false, "error": message, "error_code": code}),
            );
            return;
        }
    };
    // The Mac is back: the next read that fails for its absence starts a new episode.
    #[cfg(target_os = "linux")]
    projected.away.back();
    projected.link.serve_with(reader, framed(writer), projected.ext());
    // A head left without its Mac ends at its head once no dial comes back (module docs).
    #[cfg(target_os = "linux")]
    if let Some(name) = serde_json::from_str::<Value>(first)
        .ok()
        .and_then(|line| line.get("name").and_then(Value::as_str).map(str::to_owned))
    {
        watch_head_alone(name, projected);
    }
}

/// Where an away episode's notice goes: `(mount point, chat also told, prompt id, notice title,
/// notice text)`.
/// The daemon installs it once ([`tell_away_with`]); with none, nobody is told.
type AwayTeller = Box<dyn Fn(&Path, Option<&str>, &str, &str, &str) + Send + Sync>;

fn away_teller() -> &'static OnceLock<AwayTeller> {
    static TELLER: OnceLock<AwayTeller> = OnceLock::new();
    &TELLER
}

/// Sends every projection's away notices through `teller` (the first call wins): the daemon
/// hands each one to the agent sessions working in the folder.
pub fn tell_away_with(
    teller: impl Fn(&Path, Option<&str>, &str, &str, &str) + Send + Sync + 'static,
) {
    let _ = away_teller().set(Box::new(teller));
}

/// The sender an away notice names.
pub const AWAY_SENDER: &str = "cmux";

/// The title and body of the notice that tells the agent about away episode `report` of the
/// projection mounted at `at` (RFD 0007: "The session tells the agent once, in its context, that
/// the Mac is away and which reads failed; it does not retry on its own").
#[must_use]
pub(crate) fn away_notice(at: &Path, report: &cmux_projection::away::Report) -> (String, String) {
    let reads = if report.failed == 1 { "read" } else { "reads" };
    let title = if report.back {
        format!("The Mac was away: {} {reads} in a projected folder failed", report.failed)
    } else {
        format!("The Mac is away: {} {reads} in a projected folder failed", report.failed)
    };
    let mut body = if report.back {
        format!(
            "The Mac that projects {} was asleep or offline and is back now. The reads below \
             failed with EHOSTDOWN (\"Host is down\") while it was away; nothing retries them on \
             its own, so read them again.",
            at.display()
        )
    } else {
        format!(
            "The Mac that projects {} is asleep or offline. A read of a file not fetched from it \
             yet waits {} s, then fails with EHOSTDOWN (\"Host is down\"); files already read \
             keep working. Nothing retries on its own: read these again once the Mac is back.",
            at.display(),
            cmux_projection::link::AWAY_WAIT.as_secs()
        )
    };
    body.push_str(&format!("\nReads that failed ({}):", report.failed));
    for path in &report.paths {
        body.push_str(&format!("\n- {path}"));
    }
    let more = report.failed.saturating_sub(report.paths.len());
    if more > 0 {
        body.push_str(&format!("\n- and {more} more"));
    }
    (title, body)
}

/// The prompt text of a notice from [`AWAY_SENDER`] (acpmux's `prompt_provenance::notice_text`
/// for a `warn` notice with no host or links), so an agent or page that knows no notice reads it.
#[must_use]
pub(crate) fn away_prompt(title: &str, body: &str) -> String {
    format!("[notice from {AWAY_SENDER} · WARN] {title}\n{body}")
}

/// Tells the installed teller about episode `report` of projection `name` at `at`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn tell_away(name: &str, at: &Path, report: &cmux_projection::away::Report) {
    let (title, body) = away_notice(at, report);
    let started = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis());
    // Unique across daemon restarts: acpmux answers a resent prompt id from its log.
    let prompt_id = format!("projection-away-{name}-{started}-{}", report.episode);
    eprintln!(
        "cmux-tui: projection {name}: the Mac is away, {} reads failed; telling the agent",
        report.failed
    );
    if let Some(teller) = away_teller().get() {
        teller(at, None, &prompt_id, &title, &away_prompt(&title, &body));
    }
}

fn send_line(writer: &mut impl Write, value: &Value) -> std::io::Result<()> {
    let mut bytes = serde_json::to_vec(value).map_err(std::io::Error::other)?;
    bytes.push(b'\n');
    writer.write_all(&bytes)?;
    writer.flush()
}

mod git_stat;
mod mounting;
mod reap;
mod way_back;

#[cfg(target_os = "linux")]
use mounting::watch_head_alone;
pub use mounting::{FSNAME, fsname_for};
#[cfg(all(test, target_os = "linux"))]
use mounting::{HEAD_ALONE_GRACE_FOR, fnv, mount, swap_link_served, with_pins};
#[cfg(test)]
use mounting::{allow_redial, head_only_notice, mount_point};
use mounting::{attach, head_only};
pub use reap::{age_once, reap_once_with, start_reaper_with};
#[cfg(all(test, target_os = "linux"))]
use way_back::detach_with_timeout;
use way_back::{WayBackLine, attached_in, end, pin_status, state_of, valid_name, way_back};
#[cfg(test)]
use way_back::{detach, detach_notice, free, pin_answer, pin_refusal, unsynced};

#[cfg(test)]
mod lifecycle_tests;
#[cfg(test)]
mod tests;
