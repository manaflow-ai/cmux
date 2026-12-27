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
            line = Vec::with_capacity(chunk.len() + chunk.len() / 64 + 2);
            line.push(BINARY_MARK);
            for &byte in chunk {
                match byte {
                    b'\n' => line.extend_from_slice(&[ESCAPE, b'n']),
                    ESCAPE => line.extend_from_slice(&[ESCAPE, ESCAPE]),
                    byte => line.push(byte),
                }
            }
        } else {
            line = Vec::with_capacity(chunk.len() / 3 * 4 + 6);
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
        self.at += count;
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
pub(crate) fn tell_away_with(
    teller: impl Fn(&Path, Option<&str>, &str, &str, &str) + Send + Sync + 'static,
) {
    let _ = away_teller().set(Box::new(teller));
}

/// The sender an away notice names.
pub(crate) const AWAY_SENDER: &str = "cmux";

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

#[derive(Deserialize)]
struct WayBackLine {
    name: String,
    #[serde(default)]
    paths_bytes: u64,
    /// [`BROUGHT_BACK`]'s mark.
    #[serde(default)]
    mark: Option<String>,
    /// [`RELEASE`]'s reason.
    #[serde(default)]
    why: Option<String>,
    /// [`PIN`]'s and [`UNPIN`]'s path, relative to the projected folder.
    #[serde(default)]
    path: Option<String>,
    /// [`WARM`]'s paths, relative to the projected folder.
    #[serde(default)]
    paths: Vec<String>,
    /// [`DETACH`]'s chat: the one that removed the folder.
    #[serde(default)]
    chat: Option<String>,
    /// [`HEAD_ONLY`]'s reason: why the whole folder will not come.
    #[serde(default)]
    reason: Option<String>,
    /// [`LAYER`]: leave dependency, cache and build folders out of the listing
    /// (`cmux_projection::layer::Layer::collect_pruned`); they follow it as `pruned_bytes`.
    #[serde(default)]
    prune: bool,
}

/// A projection name: 1-64 letters, digits, `-` or `_`.
fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name.bytes().all(|byte| byte.is_ascii_alphanumeric() || b"-_".contains(&byte))
}

/// The state folder of projection `name` (upper layer, whiteouts, cache).
fn state_of(name: &str) -> Result<PathBuf, Refusal> {
    crate::platform::workspace_state_dir()
        .map(|dir| dir.join("projections").join(name))
        .ok_or(("projection.unavailable", "no state folder".to_owned()))
}

/// Serves one of Bring Back's dials (module docs): its answer line on `writer`, the bytes after
/// it through `framed(writer)` (text lines on a `"lines": true` dial), or the refusal.
fn way_back<W: Write, F: Write>(
    cmd: &str,
    first: &str,
    id: &Value,
    reader: &mut impl Read,
    mut writer: W,
    framed: impl FnOnce(W) -> F,
) {
    let (data, body) = match way_back_answer(cmd, first, reader) {
        Ok(answer) => answer,
        Err((code, message)) => {
            let _ = send_line(
                &mut writer,
                &json!({"id": id, "ok": false, "error": message, "error_code": code}),
            );
            return;
        }
    };
    if send_line(&mut writer, &json!({"id": id, "ok": true, "data": data})).is_err() {
        return;
    }
    // Past the answer line an error just ends the stream; the Mac sees it short.
    let mut body_writer = std::io::BufWriter::with_capacity(256 * 1024, framed(writer));
    let _ = match body {
        WayBackBody::None => Ok(()),
        WayBackBody::Bytes(bytes) => body_writer.write_all(&bytes),
        WayBackBody::Files(state, paths) => {
            cmux_projection::layer::send_files(&state, &paths, &mut body_writer)
                .map(|_| ())
                .map_err(std::io::Error::other)
        }
    };
    let _ = body_writer.flush();
}

/// What one of Bring Back's dials sends after its answer line.
enum WayBackBody {
    None,
    Bytes(Vec<u8>),
    Files(PathBuf, Vec<String>),
}

/// The `data` of one of Bring Back's answers and the bytes that follow it, after reading what
/// the dial sends.
fn way_back_answer(
    cmd: &str,
    first: &str,
    reader: &mut impl Read,
) -> Result<(Value, WayBackBody), Refusal> {
    let line: WayBackLine = serde_json::from_str(first)
        .map_err(|error| ("projection.params_invalid", format!("bad request: {error}")))?;
    if !valid_name(&line.name) {
        return Err(("projection.params_invalid", "a name is 1-64 letters, digits, - or _".into()));
    }
    let state = state_of(&line.name)?;
    let io = |error: &dyn std::fmt::Display| ("projection.io", error.to_string());
    match cmd {
        LAYER => {
            if !state.is_dir() {
                return Err(("projection.unknown", format!("no projection {} here", line.name)));
            }
            // Taken before the listing: a write between the two makes the mark older than the
            // listing, so `projection.brought_back` finds it changed and keeps everything.
            let mark = cmux_projection::state::mark(&state).map_err(|error| io(&error))?;
            let (layer, pruned) = if line.prune {
                cmux_projection::layer::Layer::collect_pruned(&state)
            } else {
                cmux_projection::layer::Layer::collect(&state).map(|layer| (layer, Vec::new()))
            }
            .map_err(|error| io(&error))?;
            let mut encoded = layer.encode().map_err(|error| io(&error))?;
            let data = if line.prune {
                // The pruned folders follow the listing, so a dial with thousands of them
                // (`__pycache__` in every package) never makes a long answer line.
                let more = cmux_projection::layer::Layer::encode_pruned(&pruned)
                    .map_err(|error| io(&error))?;
                let data = json!({"bytes": encoded.len(), "upper": layer.upper.len(),
                "whiteouts": layer.whiteouts.len(), "mark": mark,
                "pruned_bytes": more.len(), "kept_on_machine": {
                    "folders": pruned.len(),
                    "files": pruned.iter().map(|folder| folder.files).sum::<u64>(),
                    "bytes": pruned.iter().map(|folder| folder.bytes).sum::<u64>(),
                }});
                encoded.extend_from_slice(&more);
                data
            } else {
                json!({"bytes": encoded.len(), "upper": layer.upper.len(),
                       "whiteouts": layer.whiteouts.len(), "mark": mark})
            };
            Ok((data, WayBackBody::Bytes(encoded)))
        }
        UNSYNCED => {
            if !state.is_dir() {
                return Err(("projection.unknown", format!("no projection {} here", line.name)));
            }
            Ok((unsynced(&state, line.prune).map_err(|error| io(&error))?, WayBackBody::None))
        }
        FILES => {
            if line.paths_bytes > MAX_PATHS_BYTES {
                return Err(("projection.too_large", "too many paths".into()));
            }
            let mut raw = Vec::new();
            reader.take(line.paths_bytes).read_to_end(&mut raw).map_err(|error| io(&error))?;
            if raw.len() as u64 != line.paths_bytes {
                return Err(("projection.io", "the dial ended inside the paths".into()));
            }
            let text = String::from_utf8(raw)
                .map_err(|_| ("projection.params_invalid", "paths are not UTF-8".to_owned()))?;
            let paths: Vec<String> =
                text.lines().filter(|path| !path.is_empty()).map(str::to_owned).collect();
            Ok((json!({}), WayBackBody::Files(state, paths)))
        }
        BROUGHT_BACK | RELEASE => Ok((free(cmd, &line, &state)?, WayBackBody::None)),
        DETACH => Ok((detach(&line, &state)?, WayBackBody::None)),
        PIN | UNPIN | PINS | WARM => Ok((pin_answer(cmd, &line)?, WayBackBody::None)),
        SYNC_STATUS => Ok((sync_status::answer(&line)?, WayBackBody::None)),
        HEAD_ONLY => Ok((head_only(&line)?, WayBackBody::None)),
        _ => {
            end(
                &mut projections().lock().unwrap_or_else(PoisonError::into_inner),
                &line.name,
                None,
            );
            let dropped = state.is_dir();
            if dropped {
                std::fs::remove_dir_all(&state).map_err(|error| io(&error))?;
            }
            Ok((json!({"dropped": dropped}), WayBackBody::None))
        }
    }
}

/// The most pruned folders [`UNSYNCED`]'s answer names.
const UNSYNCED_FOLDERS: usize = 256;

/// [`UNSYNCED`]'s answer for the projection whose state folder is `state` (module docs).
fn unsynced(state: &Path, prune: bool) -> anyhow::Result<Value> {
    let (layer, pruned) = if prune {
        cmux_projection::layer::Layer::collect_pruned(state)?
    } else {
        (cmux_projection::layer::Layer::collect(state)?, Vec::new())
    };
    let (files, bytes) = layer
        .upper
        .iter()
        .filter(|entry| entry.kind != cmux_projection::manifest::Kind::Dir)
        .fold((0u64, 0u64), |(files, bytes), entry| (files + 1, bytes + entry.size));
    Ok(if prune {
        json!({"files": files, "bytes": bytes, "deleted": layer.whiteouts.len(),
        "kept_on_machine": {
            "folders": pruned.len(),
            "files": pruned.iter().map(|folder| folder.files).sum::<u64>(),
            "bytes": pruned.iter().map(|folder| folder.bytes).sum::<u64>(),
            "paths": pruned.iter().take(UNSYNCED_FOLDERS).map(|f| &f.path).collect::<Vec<_>>(),
        }})
    } else {
        json!({"files": files, "bytes": bytes, "deleted": layer.whiteouts.len()})
    })
}

/// [`PIN`], [`UNPIN`] or [`PINS`] of projection `line.name`, mounted here (module docs).
fn pin_answer(cmd: &str, line: &WayBackLine) -> Result<Value, Refusal> {
    let projected =
        projections().lock().unwrap_or_else(PoisonError::into_inner).get(&line.name).cloned();
    let Some(projected) = projected else {
        return Err((
            "projection.unknown",
            format!("projection {} is not mounted here", line.name),
        ));
    };
    let Some(pins) = projected.pins() else {
        return Err(("projection.unavailable", "projected folders mount on Linux only".into()));
    };
    let path = || {
        line.path.as_deref().ok_or(("projection.params_invalid", format!("{cmd} needs the path")))
    };
    let mut data = match cmd {
        PIN => {
            let path = path()?;
            let report = pins
                .pin(path)
                .map_err(|errno| pin_refusal(errno, path, "not in the projected folder"))?;
            let away = report.first_error == Some(cmux_projection::FetchError::Away.errno());
            json!({"path": path, "files": report.files, "bytes": report.bytes,
                   "fetched_bytes": report.fetched_bytes, "failed": report.failed,
                   "first_error": report.first_error, "away": away})
        }
        UNPIN => {
            let path = path()?;
            pins.unpin(path).map_err(|errno| pin_refusal(errno, path, "not pinned"))?;
            json!({"path": path, "unpinned": true})
        }
        WARM => {
            // A cache fill, not a pin: no pin status in its answer.
            let report = pins.warm(&line.paths, WARM_MAX_FILES, WARM_MAX_BYTES);
            let away = report.first_error == Some(cmux_projection::FetchError::Away.errno());
            return Ok(json!({"files": report.files, "bytes": report.bytes,
                             "fetched_bytes": report.fetched_bytes, "failed": report.failed,
                             "first_error": report.first_error, "away": away}));
        }
        _ => json!({}),
    };
    if let (Some(fields), Value::Object(status)) = (data.as_object_mut(), pin_status(pins)) {
        fields.extend(status);
    }
    Ok(data)
}

/// A pin's or an unpin's `errno` as an answer's code and message.
/// `missing` says what `ENOENT` means for it.
fn pin_refusal(errno: i32, path: &str, missing: &str) -> Refusal {
    let shown = if path.is_empty() { "the whole folder" } else { path };
    match errno {
        libc::ENOENT => ("projection.not_found", format!("{shown}: {missing}")),
        libc::ENOSPC => (
            "projection.no_space",
            format!("{shown}: pinning it would leave too little free disk on this machine"),
        ),
        libc::EINVAL => ("projection.params_invalid", format!("{shown}: not a path in the folder")),
        errno => {
            ("projection.io", format!("{shown}: {}", std::io::Error::from_raw_os_error(errno)))
        }
    }
}

/// `{"pinned_bytes", "pins"}` of `overlay` (module docs).
fn pin_status(overlay: &cmux_projection::overlay::Overlay) -> Value {
    let pins: Vec<Value> = overlay
        .pin_states()
        .into_iter()
        .map(|pin| {
            let complete = pin.complete();
            let mut value = serde_json::to_value(pin).unwrap_or(Value::Null);
            if let Some(fields) = value.as_object_mut() {
                fields.insert("complete".into(), Value::Bool(complete));
            }
            value
        })
        .collect();
    json!({"pinned_bytes": overlay.pinned_bytes(), "pins": pins})
}

impl Projected {
    /// The overlay whose pins this mount keeps.
    #[cfg(target_os = "linux")]
    fn pins(&self) -> Option<&cmux_projection::overlay::Overlay> {
        Some(&self.overlay)
    }

    /// None off Linux, where nothing mounts.
    #[cfg(not(target_os = "linux"))]
    fn pins(&self) -> Option<&cmux_projection::overlay::Overlay> {
        None
    }
}

/// [`BROUGHT_BACK`] or [`RELEASE`] of projection `line.name`, whose state folder is `state`: the
/// record says why, the projection ends and its state goes; the bytes freed. A brought-back upper
/// layer written since the Mac's mark (before the unmount or after it) stays whole:
/// `projection.edited_since`.
fn free(cmd: &str, line: &WayBackLine, state: &Path) -> Result<Value, Refusal> {
    use cmux_projection::reap::{self, Why};
    use cmux_projection::state::{self as record, BroughtBack, Release, Released};
    let io = |error: std::io::Error| ("projection.io", error.to_string());
    let edited = |now: String| {
        let message = format!("the upper layer changed since Bring Back read it (now {now})");
        ("projection.edited_since", message)
    };
    let now = record::ms_of(std::time::SystemTime::now());
    // Held throughout: no mount of this name starts while its state goes.
    let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    let record = record::read(state);
    let recorded_at = record
        .as_ref()
        .map(|r| r.at.clone())
        .or_else(|| table.get(&line.name).map(|projected| projected.at.clone()))
        .unwrap_or_default();
    // Detach gave up this path. Only the state directory still belongs to this projection.
    let at = (!recorded_at.as_os_str().is_empty() && record.is_none_or(|r| r.detached.is_none()))
        .then_some(recorded_at.as_path());
    let why = if cmd == BROUGHT_BACK {
        let Some(mark) = line.mark.as_deref() else {
            return Err(("projection.params_invalid", "brought_back needs the mark".into()));
        };
        if !state.is_dir() {
            return Err(("projection.unknown", format!("no projection {} here", line.name)));
        }
        let current = record::mark(state).map_err(io)?;
        if current != mark {
            return Err(edited(current));
        }
        record::update(state, &recorded_at, |found| {
            found.brought_back = Some(BroughtBack { ms: now, mark: mark.to_owned() });
        })
        .map_err(io)?;
        end(&mut table, &line.name, at);
        // A write that landed before the unmount is in the upper layer now.
        let current = record::mark(state).map_err(io)?;
        if current != mark {
            return Err(edited(current));
        }
        Why::BroughtBack
    } else {
        let Some(release) = Release::parse(line.why.as_deref().unwrap_or("archived")) else {
            return Err(("projection.params_invalid", "why is archived or deleted".into()));
        };
        if state.is_dir() {
            record::update(state, &recorded_at, |found| {
                found.released = Some(Released { ms: now, why: release });
            })
            .map_err(io)?;
        }
        end(&mut table, &line.name, at);
        release.into()
    };
    let freed = reap::free_projection(state, at, why);
    drop(table);
    let freed = freed.map_err(io)?;
    eprintln!("cmux projection: freed {} ({}): {freed} bytes", state.display(), why.as_str());
    Ok(json!({"freed_bytes": freed, "dropped": true}))
}

/// The notice that tells the agent folder `at` was removed from its chat.
#[must_use]
pub(crate) fn detach_notice(at: &Path) -> (String, String) {
    let title = format!("The folder {} was removed from this chat", at.display());
    let body = format!(
        "The person removed {} from this chat. It is no longer mounted here: new reads of it fail \
         and every write is refused (EROFS, read-only file system). Nothing you wrote there is \
         lost: your edits up to now are kept on this machine for the person to bring back to \
         their Mac or discard. Do not recreate the folder or copy its files elsewhere to get \
         around this; carry on with the folders this chat still has.",
        at.display()
    );
    (title, body)
}

/// [`DETACH`] of projection `line.name`, whose state folder is `state`: sealed now, unmounted
/// lazily, recorded detached, the agents told. Never deletes state.
fn detach(line: &WayBackLine, state: &Path) -> Result<Value, Refusal> {
    detach_with_timeout(line, state, std::time::Duration::from_secs(5))
}

fn detach_with_timeout(
    line: &WayBackLine,
    state: &Path,
    drain_timeout: std::time::Duration,
) -> Result<Value, Refusal> {
    #[cfg(not(target_os = "linux"))]
    let _ = drain_timeout;
    use cmux_projection::state::{self as record, Detached};
    let io = |error: std::io::Error| ("projection.io", error.to_string());
    if !state.is_dir() {
        return Err(("projection.unknown", format!("no projection {} here", line.name)));
    }
    if let Some(chat) = line.chat.as_deref()
        && (chat.is_empty() || chat.len() > 128 || chat.chars().any(char::is_control))
    {
        return Err(("projection.params_invalid", "chat is a chat id".into()));
    }
    let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    #[cfg(target_os = "linux")]
    if let Some(projected) = table.get(&line.name).cloned() {
        // An admitted copy-up can be waiting for bytes from the Mac. Other projections
        // must remain usable while it finishes. Only unmount the instance we sealed.
        drop(table);
        if !projected.overlay.seal(drain_timeout) {
            return Err((
                "projection.busy",
                format!(
                    "projection {} is draining admitted writes; new writes are refused, \
                     mount and edits are kept; retry detach when the writes finish",
                    line.name
                ),
            ));
        }
        table = projections().lock().unwrap_or_else(PoisonError::into_inner);
        if !table.get(&line.name).is_some_and(|current| Arc::ptr_eq(current, &projected)) {
            return Err((
                "projection.busy",
                format!("projection {} changed during detach", line.name),
            ));
        }
    }
    let found = table.remove(&line.name);
    let previous = record::read(state);
    let already_detached = previous.as_ref().is_some_and(|r| r.detached.is_some());
    let at = previous
        .map(|found| found.at)
        .or_else(|| found.as_ref().map(|projected| projected.at.clone()));
    let recorded_at = at.clone().unwrap_or_default();
    let was_mounted = found.is_some();
    if let Some(projected) = found {
        projected.link.detach();
        #[cfg(target_os = "linux")]
        {
            // Out of the folder tree now; the session ends once the last open file closes.
            cmux_projection::mount::unmount_stale(&projected.at);
            // The empty mount point goes too, so a write there after the removal fails (ENOENT)
            // instead of landing on this machine's disk outside every projection. Only if empty.
            let _ = std::fs::remove_dir(&projected.at);
            if let Some(mounted) =
                projected.mounted.lock().unwrap_or_else(PoisonError::into_inner).take()
            {
                let _ = std::thread::Builder::new()
                    .name("projection-detach".into())
                    .spawn(move || mounted.unmount());
            }
        }
    } else if !already_detached && !table.values().any(|other| Some(&other.at) == at.as_ref()) {
        end(&mut table, &line.name, at.as_deref());
    }
    let now = record::ms_of(std::time::SystemTime::now());
    record::update(state, &recorded_at, |found| {
        found.detached = Some(Detached { ms: now, chat: line.chat.clone() });
    })
    .map_err(io)?;
    drop(table);
    let mark = record::mark(state).map_err(io)?;
    eprintln!(
        "cmux projection: detached {} ({}), edits kept at mark {mark}",
        line.name,
        recorded_at.display()
    );
    if let Some(teller) = away_teller().get() {
        let (title, body) = detach_notice(&recorded_at);
        let prompt_id = format!("projection-detach-{}-{now}", line.name);
        teller(&recorded_at, line.chat.as_deref(), &prompt_id, &title, &away_prompt(&title, &body));
    }
    Ok(json!({"detached": true, "was_mounted": was_mounted, "mark": mark}))
}

/// Ends projection `name`: this daemon's mount of it, or a dead daemon's mount left at `at`.
/// `table` is [`projections`], held.
fn end(table: &mut HashMap<String, Arc<Projected>>, name: &str, at: Option<&Path>) {
    if let Some(old) = table.remove(name) {
        old.link.detach();
        #[cfg(target_os = "linux")]
        if let Some(mounted) = old.mounted.lock().unwrap_or_else(PoisonError::into_inner).take() {
            mounted.unmount();
        }
        return;
    }
    #[cfg(target_os = "linux")]
    if let Some(at) = at.filter(|at| is_mount(at)) {
        cmux_projection::mount::unmount_stale(at);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = at;
}

/// Whether `at` is a mount point (or a dead one: a FUSE mount whose daemon is gone fails `stat`).
#[cfg(target_os = "linux")]
fn is_mount(at: &Path) -> bool {
    use std::os::unix::fs::MetadataExt as _;
    match (std::fs::symlink_metadata(at), at.parent().map(std::fs::metadata)) {
        (Err(error), _) => error.kind() != std::io::ErrorKind::NotFound,
        (Ok(meta), Some(Ok(parent))) => meta.dev() != parent.dev(),
        (Ok(_), _) => false,
    }
}

fn attached_in(state: &Path, at: &Path) {
    let now = cmux_projection::state::ms_of(std::time::SystemTime::now());
    let _ = cmux_projection::state::update(state, at, |record| {
        record.attached_ms = now;
        // Served again: the folder is back in a chat.
        record.detached = None;
    });
}

/// The reaper's view of this daemon's mounts ([`cmux_projection::reap::Live`]).
struct DaemonMounts;

impl cmux_projection::reap::Live for DaemonMounts {
    fn mounted(&self, name: &str) -> bool {
        projections().lock().unwrap_or_else(PoisonError::into_inner).contains_key(name)
    }

    fn end(
        &self,
        name: &str,
        at: Option<&Path>,
        only_if_idle: bool,
        still_eligible: &dyn Fn() -> bool,
        free: &mut dyn FnMut() -> std::io::Result<u64>,
    ) -> Option<std::io::Result<u64>> {
        let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
        if (only_if_idle && table.contains_key(name)) || !still_eligible() {
            return None;
        }
        end(&mut table, name, at);
        Some(free())
    }
}

/// One reaper pass now: this machine's chats from acpmux at `acpmux_socket`, then
/// [`cmux_projection::reap::pass`] over the projections' state. Logs each reclaim.
pub fn reap_once(acpmux_socket: Option<&Path>) -> cmux_projection::reap::Report {
    use cmux_projection::reap;
    let chats = acpmux_socket.map_or_else(reap::Chats::unread, |socket| {
        (crate::server_hooks::server_hooks().machine_chats)(socket, CHATS_WITHIN)
    });
    let started = std::time::Instant::now();
    let places = reap::Places {
        projections: crate::platform::workspace_state_dir().map(|dir| dir.join("projections")),
    };
    let report = reap::pass(
        &places,
        &chats,
        &DaemonMounts,
        std::time::SystemTime::now(),
        &reap::Limits::default(),
    );
    for reclaim in &report.reclaimed {
        eprintln!(
            "cmux projection reaper: freed {} ({}): {} bytes",
            reclaim.path.display(),
            reclaim.why.as_str(),
            reclaim.bytes
        );
    }
    for (path, error) in &report.failed {
        eprintln!("cmux projection reaper: could not free {}: {error}", path.display());
    }
    if !report.reclaimed.is_empty() || report.deferred > 0 {
        eprintln!(
            "cmux projection reaper: pass freed {} bytes in {} folders ({} left for the next \
             pass; chat list {}) in {} ms",
            report.bytes(),
            report.reclaimed.len(),
            report.deferred,
            if chats.complete { "read" } else { "not read" },
            started.elapsed().as_millis()
        );
    }
    report
}

/// One aging pass over every projection's content store
/// (`cmux_projection::overlay::content::Content::age`: unread bytes go cold, then are deleted
/// unless pinned): a mounted one through its overlay, an unmounted one through
/// `cmux_projection::overlay::age_unmounted` (its persisted pins; compress-only when they cannot
/// be read), with the projection table locked so no mount opens that store meanwhile. Then the machine's held number (`cmux_projection::hold::held`) written to
/// `projection-held.json` in the workspace state folder for NOW's now-bytes source. Logs both.
pub fn age_once() -> Option<cmux_projection::hold::Held> {
    let started = std::time::Instant::now();
    #[cfg(target_os = "linux")]
    {
        let now = std::time::SystemTime::now();
        let aging = cmux_projection::overlay::content::Aging::default();
        let live: Vec<(String, Arc<Projected>)> = projections()
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .iter()
            .map(|(name, projected)| (name.clone(), projected.clone()))
            .collect();
        let log = |name: &str, how: &str, report: &cmux_projection::overlay::content::AgeReport| {
            if report.went_cold_blobs + report.deleted_blobs > 0 {
                eprintln!(
                    "cmux projection aging: {name}{how}: {} blobs cold ({} bytes, {} saved), {} \
                     deleted ({} bytes freed); holds {} bytes",
                    report.went_cold_blobs,
                    report.went_cold_bytes,
                    report.went_cold_saved_bytes,
                    report.deleted_blobs,
                    report.deleted_stored_bytes,
                    report.held_bytes()
                );
            }
        };
        for (name, projected) in live {
            let Some(report) = projected.overlay.age(now, &aging) else { continue };
            log(&name, "", &report);
        }
        let states = crate::platform::workspace_state_dir().map(|dir| dir.join("projections"));
        for entry in states.iter().flat_map(std::fs::read_dir).flatten().filter_map(Result::ok) {
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else { continue };
            // Held across the pass: a mount of this name waits for it (`mount` opens the store
            // with the table locked), as the reaper's frees do.
            let table = projections().lock().unwrap_or_else(PoisonError::into_inner);
            if table.contains_key(&name) {
                continue;
            }
            let report = cmux_projection::overlay::age_unmounted(&entry.path(), now, &aging);
            drop(table);
            if let Some(report) = report {
                log(&name, " (unmounted)", &report);
            }
        }
    }
    let state = crate::platform::workspace_state_dir()?;
    let held = cmux_projection::hold::held(&state.join("projections"));
    let line = serde_json::to_vec(&json!({
        "schema": "projection-held/v1",
        "at": std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs(),
        "held": held,
    }))
    .ok()?;
    let to = state.join("projection-held.json");
    let temp = to.with_extension("json.new");
    if std::fs::write(&temp, line).and_then(|()| std::fs::rename(&temp, &to)).is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    eprintln!(
        "cmux projection held: {} logical bytes ({} stored, {} duplicate) in {} blobs ({} cold) \
         over {} projections, in {} ms",
        held.logical_bytes,
        held.stored_bytes,
        held.duplicate_bytes,
        held.blobs,
        held.cold_blobs,
        held.projections,
        started.elapsed().as_millis()
    );
    Some(held)
}

/// Starts the reaper thread: a pass [`REAP_FIRST_AFTER`] the daemon starts, then every
/// [`REAP_EVERY`]. Only where this daemon serves projections (Linux, with file roots), and once.
pub fn start_reaper(acpmux_socket: Option<PathBuf>) {
    static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    if let Some(state) = crate::platform::workspace_state_dir() {
        match git_stat::heal(&state.join("projections")) {
            Ok(true) => {
                eprintln!("cmux projection: git settings: dropped a torn mounts file's tail");
            }
            Ok(false) => {}
            Err(error) => eprintln!("cmux projection: git settings: heal: {error}"),
        }
    }
    if advertised().is_empty() || STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    let spawned =
        std::thread::Builder::new().name("cmux-projection-reaper".into()).spawn(move || {
            std::thread::sleep(REAP_FIRST_AFTER);
            loop {
                reap_once(acpmux_socket.as_deref());
                age_once();
                std::thread::sleep(REAP_EVERY);
            }
        });
    if let Err(error) = spawned {
        eprintln!("cmux projection reaper: not started: {error}");
    }
}

fn allow_redial(state: &Path, name: &str) -> Result<(), Refusal> {
    if cmux_projection::state::read(state).is_some_and(|record| record.detached.is_some()) {
        return Err((
            "projection.detached",
            format!("projection {name} was removed from its chat"),
        ));
    }
    Ok(())
}

/// Reads the dial's manifest and mounts it (or finds the mount it attaches to again).
fn attach(
    first: &str,
    reader: &mut impl Read,
    roots: &[PathBuf],
) -> Result<(Arc<Projected>, Value), Refusal> {
    let line: ServeLine = serde_json::from_str(first)
        .map_err(|error| ("projection.params_invalid", format!("bad request: {error}")))?;
    if line.cmd != SERVE {
        return Err(("projection.params_invalid", "not projection.serve".into()));
    }
    if !valid_name(&line.name) {
        return Err(("projection.params_invalid", "a name is 1-64 letters, digits, - or _".into()));
    }
    if line.manifest_bytes > MAX_MANIFEST_BYTES {
        return Err(("projection.too_large", "the manifest is too large".into()));
    }
    let at = mount_point(&line.at, roots)?;
    let mut encoded = Vec::new();
    reader
        .take(line.manifest_bytes)
        .read_to_end(&mut encoded)
        .map_err(|error| ("projection.io", format!("reading the manifest: {error}")))?;
    if encoded.len() as u64 != line.manifest_bytes {
        return Err(("projection.io", "the dial ended inside the manifest".into()));
    }
    let state = state_of(&line.name)?;
    let started = std::time::Instant::now();
    let digest = fnv(&encoded);
    let table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    let existing = table.get(&line.name).cloned();
    // A timed-out detach keeps the old overlay until its admitted edits drain. A redial
    // may supply those edits' missing bytes, but a serve/extend must not replace their state.
    #[cfg(target_os = "linux")]
    if line.extend || (!line.redial && !encoded.is_empty()) {
        allow_replacement(existing.as_ref(), &line.name)?;
    }
    if line.extend {
        drop(table);
        let (extended, data) = extend(&line.name, &at, &encoded, existing, started)?;
        // The old mount can finish extending after detach or replacement. Only a live mount
        // can refresh its record, under the same lock that removes it.
        let table = projections().lock().unwrap_or_else(PoisonError::into_inner);
        if !table.get(&line.name).is_some_and(|current| Arc::ptr_eq(current, &extended)) {
            return Err((
                "projection.unknown",
                format!("projection {} changed during extend", line.name),
            ));
        }
        attached_in(&state, &at);
        return Ok((extended, data));
    }
    // An existing server redials without a manifest. Only a new explicit serve may add back a
    // detached folder. Check alongside detach's table update, before offering a manifest retry.
    if line.redial || encoded.is_empty() {
        allow_redial(&state, &line.name)?;
    }
    let existing = existing.filter(|projected| projected.at == at);
    if let Some(projected) = existing.filter(|projected| {
        (encoded.is_empty() || projected.digest.load(Ordering::Relaxed) == digest)
            && projected.read_only == line.read_only
    }) {
        attached_in(&state, &at);
        drop(table);
        // The Mac is back: a bulk copy its absence stopped goes on from where it stopped, instead
        // of leaving the folder half synced until the next mount.
        #[cfg(target_os = "linux")]
        if bulk_copy_enabled(std::env::var_os("CMUX_PROJECTION_BULK_COPY").as_deref())
            && projected.overlay.bulk_resume_after_away()
        {
            spawn_bulk_copy(projected.overlay.clone(), line.name);
        }
        let data = json!({"at": at, "attached": true, "read_only": projected.read_only});
        return Ok((projected.clone(), with_pins(data, &projected)));
    }
    drop(table);
    let mut from_store = None;
    let (manifest, digest) = if encoded.is_empty() {
        // Not mounted here (a resume, a daemon restart): the stored revision, when the Mac named one.
        let Some(revision) = &line.revision else {
            return Err(("projection.unknown", format!("no projection {} here", line.name)));
        };
        let manifest = fetch_revision(revision)?;
        from_store = Some(u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX));
        (manifest, fnv(revision.root.as_bytes()))
    } else {
        let manifest = cmux_projection::manifest::Manifest::decode(&encoded)
            .map_err(|error| ("projection.params_invalid", format!("bad manifest: {error:#}")))?;
        (manifest, digest)
    };
    let (files, bytes) = manifest.totals();
    let entries = manifest.len();
    // The upper layer and the cache: this daemon's own state, beside the folder roots, never in them.
    let projected = mount(&line, manifest, &state, &at, digest)?;
    if let (Some(dir), Some(home)) = (state.parent(), std::env::var_os("HOME"))
        && let Err(error) = git_stat::keep(dir, Path::new(&home), &at)
    {
        eprintln!("cmux-tui: projection {}: git settings: {error}", line.name);
    }
    let data = json!({
        "at": at,
        "entries": entries,
        "files": files,
        "bytes": bytes,
        "mount_ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
        "revision_ms": from_store,
        "read_only": projected.read_only,
    });
    Ok((projected.clone(), with_pins(data, &projected)))
}

/// A mount's answer `data` with its pins' status added (module docs).
fn with_pins(mut data: Value, projected: &Projected) -> Value {
    if let (Some(fields), Some(Value::Object(status))) =
        (data.as_object_mut(), projected.pins().map(pin_status))
    {
        fields.extend(status);
    }
    data
}

#[cfg(target_os = "linux")]
fn allow_replacement(existing: Option<&Arc<Projected>>, name: &str) -> Result<(), Refusal> {
    if existing.is_some_and(|projected| projected.overlay.is_sealed()) {
        return Err((
            "projection.busy",
            format!("projection {name} is detaching; finish detach before serving it again"),
        ));
    }
    Ok(())
}

/// `projection-extend-v1`: the mount of `name` at `at` takes the full manifest `encoded` in place
/// of the one it mounted, and its sync barrier (held at the head by a `"head": true` dial) opens.
#[cfg(target_os = "linux")]
fn extend(
    name: &str,
    at: &Path,
    encoded: &[u8],
    existing: Option<Arc<Projected>>,
    started: std::time::Instant,
) -> Result<(Arc<Projected>, Value), Refusal> {
    let projected = existing
        .filter(|projected| projected.at == at)
        .ok_or_else(|| ("projection.unknown", format!("no projection {name} here to extend")))?;
    if encoded.is_empty() {
        return Err(("projection.params_invalid", "an extend carries the full manifest".into()));
    }
    let digest = fnv(encoded);
    if projected.digest.load(Ordering::Relaxed) == digest {
        // The same manifest again (a dial that retried): nothing to swap, the barrier may still wait.
        open_barrier(&projected)?;
        return Ok((projected, json!({"at": at, "extended": true, "added": 0})));
    }
    let full = cmux_projection::manifest::Manifest::decode(encoded)
        .map_err(|error| ("projection.params_invalid", format!("bad manifest: {error:#}")))?;
    let (files, bytes) = full.totals();
    let entries = full.len();
    let extended = projected.overlay.extend(Arc::new(full)).map_err(|error| match error {
        cmux_projection::lower::ExtendError::NotSuperset { .. } => {
            ("projection.extend_not_superset", error.to_string())
        }
        cmux_projection::lower::ExtendError::Done => ("projection.extend_done", error.to_string()),
    })?;
    projected.digest.store(digest, Ordering::Relaxed);
    *projected.ext.lock().unwrap_or_else(PoisonError::into_inner) = Some(extended.ext.clone());
    if let Some(mounted) = projected.mounted.lock().unwrap_or_else(PoisonError::into_inner).as_ref()
    {
        mounted.forget_inodes(&extended.changed);
    }
    open_barrier(&projected)?;
    let data = json!({
        "at": at,
        "extended": true,
        "entries": entries,
        "files": files,
        "bytes": bytes,
        "added": extended.added,
        "extend_ms": u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX),
    });
    Ok((projected, data))
}

#[cfg(not(target_os = "linux"))]
fn extend(
    _name: &str,
    _at: &Path,
    _encoded: &[u8],
    _existing: Option<Arc<Projected>>,
    _started: std::time::Instant,
) -> Result<(Arc<Projected>, Value), Refusal> {
    Err(("projection.unavailable", "projected folders mount on Linux only".into()))
}

/// The head manifest's files, by path from the folder: the sync barrier's ledger lines
/// (`cmux_git::sync_barrier::ledger_holds`) for a read of one of them, which the mount answers
/// before the extend (Read README.md in a folder whose whole listing still comes: it waited the
/// hook's 30 s and was refused). Files only: a folder's line would claim all of it, and a link's
/// target may be outside the head.
#[cfg(target_os = "linux")]
fn head_files(manifest: &cmux_projection::manifest::Manifest) -> Vec<String> {
    use cmux_projection::manifest::Kind;
    // `"/"` marks the root directory's immediate entries as present in the head mount, so shallow
    // root listings (`LS`, `Glob("*")`) and root file reads go ahead immediately while deeper
    // subtrees still wait for the full extend.
    let mut lines = vec![String::from("/")];
    lines.extend(
        (1..u32::try_from(manifest.len()).unwrap_or(u32::MAX))
            .filter(|index| manifest.entry(*index).is_some_and(|entry| entry.kind == Kind::File))
            .map(|index| manifest.path_of(index)),
    );
    lines
}

/// Marks the folder's sync barrier ready, when a `"head": true` dial left it held at the head.
#[cfg(target_os = "linux")]
fn open_barrier(projected: &Projected) -> Result<(), Refusal> {
    let held = projected.barrier.lock().unwrap_or_else(PoisonError::into_inner).take();
    match held {
        Some(barrier) => barrier
            .complete()
            .map_err(|error| ("projection.io", format!("marking the folder ready: {error}"))),
        // A head that already ended at its head ([`end_at_head`]): the whole folder is in now, so
        // its note goes.
        None if cmux_git::sync_barrier::partial(&projected.at).is_some() => {
            whole_again(&projected.at)
        }
        None => Ok(()),
    }
}

/// Marks `at` whole with a sync of its own, which takes an ended head's note away
/// (`Sync::complete`). A reader's probe holds the marker for a moment, so a busy marker is tried
/// again for a short while.
#[cfg(target_os = "linux")]
fn whole_again(at: &Path) -> Result<(), Refusal> {
    let until = std::time::Instant::now() + std::time::Duration::from_secs(2);
    loop {
        match BarrierSync::begin(at) {
            Ok(sync) => {
                return sync.complete().map_err(|error| {
                    ("projection.io", format!("marking the folder whole: {error}"))
                });
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    && std::time::Instant::now() < until =>
            {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            Err(error) => {
                return Err(("projection.io", format!("marking the folder whole: {error}")));
            }
        }
    }
}

/// [`HEAD_ONLY`] of projection `line.name`, mounted here (module docs).
fn head_only(line: &WayBackLine) -> Result<Value, Refusal> {
    let projected =
        projections().lock().unwrap_or_else(PoisonError::into_inner).get(&line.name).cloned();
    let Some(projected) = projected else {
        return Err((
            "projection.unknown",
            format!("projection {} is not mounted here", line.name),
        ));
    };
    let reason = line.reason.as_deref().map(str::trim).filter(|reason| !reason.is_empty());
    let reason = reason.unwrap_or("the Mac could not send the whole folder's listing");
    Ok(json!({"ended": end_at_head(&line.name, &projected, reason)?}))
}

/// Ends a head mount's barrier at its head: the folder reads ready with `reason` as its note
/// (`cmux_git::sync_barrier::partial`), and the agents working there are told once. False when no
/// head is held (never one, or the extend or an earlier end took it).
#[cfg(target_os = "linux")]
fn end_at_head(name: &str, projected: &Projected, reason: &str) -> Result<bool, Refusal> {
    let held = projected.barrier.lock().unwrap_or_else(PoisonError::into_inner).take();
    let Some(barrier) = held else { return Ok(false) };
    barrier
        .complete_partial(reason)
        .map_err(|error| ("projection.io", format!("ending the folder at its head: {error}")))?;
    eprintln!(
        "cmux-tui: projection {name}: the whole folder will not come ({reason}); going on with its head"
    );
    let (title, body) = head_only_notice(&projected.at, reason);
    let started = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |since| since.as_millis());
    if let Some(teller) = away_teller().get() {
        let prompt_id = format!("projection-head-only-{name}-{started}");
        teller(&projected.at, None, &prompt_id, &title, &away_prompt(&title, &body));
    }
    Ok(true)
}

#[cfg(not(target_os = "linux"))]
fn end_at_head(_name: &str, _projected: &Projected, _reason: &str) -> Result<bool, Refusal> {
    Err(("projection.unavailable", "projected folders mount on Linux only".into()))
}

/// The title and body of the notice that tells the agent a projected folder ended at its head.
#[cfg(any(target_os = "linux", test))]
#[must_use]
pub(crate) fn head_only_notice(at: &Path, reason: &str) -> (String, String) {
    let title = "Only the top of a projected folder is on this machine".to_owned();
    let body = format!(
        "The Mac could not send the whole listing of {} ({reason}). This machine has the folder's \
         own files and its harness folders (.claude, .codex, ...); the folders in it may show \
         empty here, but their files are on the Mac, not missing. To work in one of them, ask the \
         person to start a Cloud chat in that folder itself; to get one file, run \
         `cmux link access request PATH` or ask the person. Do not search this machine for them.",
        at.display()
    );
    (title, body)
}

/// The test hook for [`HEAD_ALONE_GRACE`]: one projection's name and its grace, so a test's
/// short grace never ends another test's head.
#[cfg(test)]
static HEAD_ALONE_GRACE_FOR: Mutex<Option<(String, std::time::Duration)>> = Mutex::new(None);

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn head_alone_grace(name: &str) -> std::time::Duration {
    #[cfg(test)]
    if let Some((_, grace)) = HEAD_ALONE_GRACE_FOR
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .as_ref()
        .filter(|(named, _)| named == name)
    {
        return *grace;
    }
    let _ = name;
    HEAD_ALONE_GRACE
}

/// Watches a head mount whose dial just ended: once no Mac dial has been attached for
/// [`HEAD_ALONE_GRACE`] while its barrier is still held at the head, it ends at its head
/// ([`end_at_head`]). Stops when the barrier goes (the extend, a [`HEAD_ONLY`]) or the mount is no
/// longer the one served under `name`.
#[cfg(target_os = "linux")]
fn watch_head_alone(name: String, projected: Arc<Projected>) {
    let held = |projected: &Projected| {
        projected.barrier.lock().unwrap_or_else(PoisonError::into_inner).is_some()
    };
    if !held(&projected) {
        return;
    }
    let _ = std::thread::Builder::new().name("projection-head-alone".into()).spawn(move || {
        let grace = head_alone_grace(&name);
        let step = (grace / 20)
            .clamp(std::time::Duration::from_millis(10), std::time::Duration::from_secs(1));
        let mut quiet_since = std::time::Instant::now();
        loop {
            std::thread::sleep(step);
            let live = projections()
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .get(&name)
                .is_some_and(|current| Arc::ptr_eq(current, &projected));
            if !live || !held(&projected) {
                return;
            }
            if projected.link.attached() {
                quiet_since = std::time::Instant::now();
            } else if quiet_since.elapsed() >= grace {
                let reason = "the Mac went away before it sent the whole folder's listing";
                if let Err((_, error)) = end_at_head(&name, &projected, reason) {
                    eprintln!("cmux-tui: projection {name}: {error}");
                }
                return;
            }
        }
    });
}

/// `at` as a mount point: absolute, below one of `roots`, and a folder that is empty (made when
/// missing). A dead mount left there by an earlier daemon is cleared first.
fn mount_point(at: &str, roots: &[PathBuf]) -> Result<PathBuf, Refusal> {
    let path = PathBuf::from(at);
    let refused = |why: &str| ("projection.params_invalid", format!("{at}: {why}"));
    if !path.is_absolute()
        || path.components().any(|part| {
            !matches!(part, std::path::Component::Normal(_) | std::path::Component::RootDir)
        })
    {
        return Err(refused("not an absolute, plain path"));
    }
    let parent = path.parent().ok_or_else(|| refused("no folder above it"))?;
    // Resolve the nearest existing ancestor first. This validates symlinked and existing
    // components before creating anything, so a rejected request cannot leave an arbitrary tree
    // outside the daemon's approved roots.
    let mut existing = parent;
    while !existing.exists() {
        existing = existing.parent().ok_or_else(|| refused("no existing ancestor"))?;
    }
    let existing = std::fs::canonicalize(existing).map_err(|error| refused(&error.to_string()))?;
    let below = roots
        .iter()
        .any(|root| std::fs::canonicalize(root).is_ok_and(|root| existing.starts_with(&root)));
    if !below {
        return Err(refused("outside this machine's file roots"));
    }
    std::fs::create_dir_all(parent).map_err(|error| refused(&error.to_string()))?;
    let parent = std::fs::canonicalize(parent).map_err(|error| refused(&error.to_string()))?;
    if !parent.starts_with(&existing)
        || !roots
            .iter()
            .any(|root| std::fs::canonicalize(root).is_ok_and(|root| parent.starts_with(&root)))
    {
        return Err(refused("mount point parent changed while creating it"));
    }
    let path = parent.join(path.file_name().ok_or_else(|| refused("no name"))?);
    if let Ok(meta) = std::fs::symlink_metadata(&path) {
        if meta.file_type().is_symlink() {
            return Err(refused("mount point is a symlink"));
        }
        if !meta.is_dir() {
            return Err(refused("mount point is not a folder"));
        }
    }
    #[cfg(target_os = "linux")]
    if !projections()
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .values()
        .any(|projected| projected.at == path)
    {
        cmux_projection::mount::unmount_stale(&path);
    }
    Ok(path)
}

#[cfg(target_os = "linux")]
fn mount(
    line: &ServeLine,
    manifest: cmux_projection::manifest::Manifest,
    state: &Path,
    at: &Path,
    digest: u64,
) -> Result<Arc<Projected>, Refusal> {
    use std::os::unix::fs::MetadataExt as _;
    let mut table = projections().lock().unwrap_or_else(PoisonError::into_inner);
    let name = &line.name;
    let head = line.head;
    let from = line.from.as_deref();
    // Preparing a manifest can overlap detach. Recheck under the lock that detach
    // holds, before replacing a mount or clearing its persisted detached state.
    if line.redial || line.manifest_bytes == 0 {
        allow_redial(state, name)?;
    }
    allow_replacement(table.get(name), name)?;
    // A barrier the old mount held at its head: a remount that is no head dial has the whole
    // folder to offer, so it opens (below, once that mount is up); another head dial takes its own.
    let mut old_barrier = None;
    // Another manifest for the same name (the Mac's folder changed shape): the old mount goes.
    if let Some(old) = table.remove(name) {
        old_barrier = old.barrier.lock().unwrap_or_else(PoisonError::into_inner).take();
        old.link.detach();
        if let Some(mounted) = old.mounted.lock().unwrap_or_else(PoisonError::into_inner).take() {
            mounted.unmount();
        }
    }
    let io =
        |what: &str, error: &dyn std::fmt::Display| ("projection.io", format!("{what}: {error}"));
    std::fs::create_dir_all(at).map_err(|error| io("making the mount point", &error))?;
    let busy = std::fs::read_dir(at)
        .map_err(|error| io("reading the mount point", &error))?
        .next()
        .is_some();
    if busy {
        return Err(("projection.busy", format!("{} is not empty", at.display())));
    }
    std::fs::create_dir_all(state).map_err(|error| io("making the projection's state", &error))?;
    let meta = std::fs::metadata(state).map_err(|error| io("reading the state folder", &error))?;
    // A head's files are in place as soon as it mounts (a read fetches them from the Mac), so its
    // barrier says so ([`head_files`]) and a read-only tool on one goes ahead before the extend.
    let head_files = if head { head_files(&manifest) } else { Vec::new() };
    let link = Arc::new(cmux_projection::link::Link::default());
    let fetch: Arc<dyn cmux_projection::Fetch> = link.clone();
    let away = {
        let (name, at) = (name.to_owned(), at.to_path_buf());
        cmux_projection::away::Away::new(move |report| tell_away(&name, &at, &report))
    };
    let overlay = cmux_projection::overlay::Overlay::open(
        Arc::new(manifest),
        state,
        fetch,
        (meta.uid(), meta.gid()),
    )
    .map_err(|error| io("opening the projection", &format!("{error:#}")))?
    .with_away(away.clone());
    // RFD 0065 piece 8: record this start's first reads and replay the last start's list.
    // `CMUX_PROJECTION_REPLAY=0` keeps the folder read-ahead alone, as before.
    let replay = std::env::var_os("CMUX_PROJECTION_REPLAY").is_none_or(|value| value != "0");
    let overlay = if replay { overlay.with_replay("start") } else { overlay };
    let overlay = Arc::new(overlay);
    let read_only = line.read_only;
    let named = cmux_projection::mount::Options {
        read_only,
        fsname: Some(fsname_for(from)),
        ..Default::default()
    };
    let mounted = match cmux_projection::mount::mount_with(overlay.clone(), at, named) {
        Ok(mounted) => Ok(mounted),
        // The Mac folder's name in the mount table is a label only: a mount that refuses it
        // mounts as before, under the plain name.
        Err(error) if from.is_some() => {
            eprintln!("cmux-tui: projection {name}: mounting with its Mac folder named: {error:#}");
            // Still read-only when asked: the label is what goes, never the guard.
            let plain = cmux_projection::mount::Options { read_only, ..Default::default() };
            cmux_projection::mount::mount_with(overlay.clone(), at, plain)
        }
        Err(error) => Err(error),
    }
    .map_err(|error| ("projection.mount_failed", format!("{error:#}")))?;
    // Pinned folders an earlier mount recorded are fetched whole in the background, so they read
    // with the Mac away again (a new manifest starts a fresh cache). Mac away: it stops at the
    // first absence, and the next mount tries again.
    if !overlay.pins().is_empty() {
        let pinned = overlay.clone();
        let _ = std::thread::Builder::new().name("projection-pins".into()).spawn(move || {
            let _ = pinned.hydrate_pins();
        });
    }
    // The last start's access list is fetched in the background, so its files are local before
    // the agent asks (it stops at the first batch the Mac is away for).
    if !overlay.replay_list().is_empty() {
        let replaying = overlay.clone();
        let _ = std::thread::Builder::new().name("projection-replay".into()).spawn(move || {
            let _ = replaying.replay_prefetch();
        });
    }
    // RFD 0065 piece 11: behind the mount, the rest of the tree comes down at low priority so the
    // folder ends up local (Leo, 2026-11-27: "first with projectionfs then with the full or
    // compressed amount fast"). On unless `CMUX_PROJECTION_BULK_COPY=0`: it rides the wire's
    // batched answers at nice 19, pauses after every batch (ten times longer while the agent's own
    // reads fault), stops when the Mac is away and never fills the cache past three quarters, so
    // the agent's reads are never behind it. Its report is logged, so a copy that stopped short
    // says why.
    if bulk_copy_enabled(std::env::var_os("CMUX_PROJECTION_BULK_COPY").as_deref()) {
        spawn_bulk_copy(overlay.clone(), name.to_owned());
    }
    let projected = Arc::new(Projected {
        link,
        digest: AtomicU64::new(digest),
        at: at.to_path_buf(),
        read_only,
        overlay: overlay.clone(),
        ext: Mutex::new(None),
        barrier: Mutex::new(None),
        mounted: Mutex::new(Some(mounted)),
        away,
    });
    table.insert(name.to_owned(), projected.clone());
    if head {
        // Its marker beside the folder is the old one's too: that sync lets go first.
        drop(old_barrier.take());
        // The mount is the head (a few entries): the harness may start, its tools wait for the extend.
        let held = BarrierSync::begin(at).map(|mut barrier| {
            // Before the head: a reader believes the ledger only past it. A failed write only
            // leaves readers waiting for the extend, as before.
            if let Err(error) = barrier.filled(&head_files) {
                eprintln!("cmux projection {name}: the head's files are not recorded: {error}");
            }
            // A daemon that ends before the extend (a restart at the machine's resume) leaves the
            // folder short of ready: this says the Mac mounts it again, so a turn waits for that
            // instead of being refused as a failed copy (acpmux `repo_sync.rs`).
            if let Err(error) = barrier.projected() {
                eprintln!(
                    "cmux projection {name}: the sync is not marked as a projection: {error}"
                );
            }
            barrier.head_ready();
            barrier
        });
        match held {
            Ok(barrier) => {
                *projected.barrier.lock().unwrap_or_else(PoisonError::into_inner) = Some(barrier);
            }
            Err(error) => {
                table.remove(name);
                projected.link.detach();
                if let Some(mounted) =
                    projected.mounted.lock().unwrap_or_else(PoisonError::into_inner).take()
                {
                    mounted.unmount();
                }
                return Err((
                    "projection.barrier_busy",
                    format!("{}: the sync barrier is not free: {error}", at.display()),
                ));
            }
        }
    } else if let Some(barrier) = old_barrier.take() {
        let _ = barrier.complete();
    } else {
        // A head sync whose daemon ended before its extend (the machine paused, a restart or a
        // handover) left the marker short of ready, and this process holds no barrier to open.
        // The Mac sends the whole manifest to a machine that forgot its mount
        // (`project_head.rs` `extend`, `serve_until_gone`), so the folder is whole now: open it.
        // Before, every later turn in the chat was refused "repository sync did not complete".
        use cmux_git::sync_barrier::{Reopen, reopen_ended};
        match reopen_ended(at) {
            Ok(Reopen::Marked) => eprintln!(
                "cmux projection {name}: mounted whole again; the sync an ended head left open is ready"
            ),
            Ok(Reopen::Nothing) => {}
            // The old daemon still holds the head's sync (an overlapping handover drains it):
            // wait for it to go, off the table's lock, while this mount stays the live one.
            Ok(Reopen::Held) => {
                let (named, folder, mine) = (name.to_owned(), at.to_path_buf(), projected.clone());
                let _ = std::thread::Builder::new().name("projection-barrier-reopen".into()).spawn(
                    move || {
                        let until = std::time::Instant::now() + REOPEN_WAIT;
                        while std::time::Instant::now() < until {
                            std::thread::sleep(std::time::Duration::from_secs(1));
                            let live = projections()
                                .lock()
                                .unwrap_or_else(PoisonError::into_inner)
                                .get(&named)
                                .is_some_and(|current| Arc::ptr_eq(current, &mine));
                            if !live {
                                return;
                            }
                            match reopen_ended(&folder) {
                                Ok(Reopen::Held) => continue,
                                Ok(Reopen::Marked) => eprintln!(
                                    "cmux projection {named}: the ended head's sync is ready, after its holder went"
                                ),
                                Ok(Reopen::Nothing) => {}
                                Err(error) => eprintln!(
                                    "cmux projection {named}: could not open the ended head's sync: {error}"
                                ),
                            }
                            return;
                        }
                    },
                );
            }
            Err(error) => {
                eprintln!("cmux projection {name}: could not open the ended head's sync: {error}");
            }
        }
    }
    // RFD 0007, seed bundles: carry is on by default. The sender's live git probe adds a depth-1
    // pack and base to the manifest, and the machine switches from projection to that repository.
    // CMUX_PROJECTION_GIT_SWAP=off is the diagnostic kill switch. The swap's `.git` link names the
    // state folder, and the machine's fs-v1 (rooted at HOME) follows only links that stay under its
    // root: with the state outside HOME, Bring Back's `.git/cmux-sync.json` read would be refused
    // (fs.permission_denied), so that folder keeps its projected `.git`.
    let home = std::env::var_os("HOME").map(PathBuf::from);
    if cmux_projection::git_swap::enabled() && swap_link_served(at, state, home.as_deref()) {
        let swapping = projected.clone();
        let (at, state) = (at.to_path_buf(), state.to_path_buf());
        let _ = std::thread::Builder::new().name("projection-git-swap".into()).spawn(move || {
            let forget =
                || match swapping.mounted.lock().unwrap_or_else(PoisonError::into_inner).as_ref() {
                    Some(mounted) => mounted.forget_entry(overlay.root(), ".git"),
                    None => Ok(()),
                };
            match cmux_projection::git_swap::run(&overlay, &forget, &at, &state) {
                Ok(outcome) => eprintln!("cmux projection: {} .git: {outcome:?}", at.display()),
                Err(error) => {
                    eprintln!("cmux projection: {} .git stays projected: {error:#}", at.display());
                }
            }
        });
    }
    // The record the reaper reads: where it is, since when, and a release or Bring Back undone (a
    // dial again means the chat is live). One that cannot be written leaves the state to the orphan grace,
    // never freed early.
    let now = cmux_projection::state::ms_of(std::time::SystemTime::now());
    let _ = cmux_projection::state::update(state, at, |record| {
        if record.created_ms == 0 {
            record.created_ms = now;
        }
        record.at = at.to_path_buf();
        record.attached_ms = now;
        record.released = None;
        record.brought_back = None;
        record.detached = None;
    });
    Ok(projected)
}

/// Whether fs-v1, rooted at `home`, follows a `.git` link from `at` into `state`: either the folder
/// is not under `home` (fs-v1 does not serve it), or the state folder is under it too, as the
/// default state folder (`~/.local/state`) is. fs-v1 matches its root as given and canonical.
#[cfg(target_os = "linux")]
pub(crate) fn swap_link_served(at: &Path, state: &Path, home: Option<&Path>) -> bool {
    let Some(home) = home else { return true };
    let spellings: Vec<PathBuf> = [Some(home.to_path_buf()), std::fs::canonicalize(home).ok()]
        .into_iter()
        .flatten()
        .collect();
    let canonical = std::fs::canonicalize(at).ok();
    let served = spellings.iter().any(|home| {
        at.starts_with(home) || canonical.as_deref().is_some_and(|at| at.starts_with(home))
    });
    !served || spellings.iter().any(|home| state.starts_with(home))
}

#[cfg(not(target_os = "linux"))]
fn mount(
    _line: &ServeLine,
    _manifest: cmux_projection::manifest::Manifest,
    _state: &Path,
    _at: &Path,
    _digest: u64,
) -> Result<Arc<Projected>, Refusal> {
    Err(("projection.unavailable", "projected folders mount on Linux only".into()))
}

/// The mount table's source for a projection: [`FSNAME`], then `:` and the Mac folder it mirrors
/// when the Mac named one, percent-encoded so no mount option separator, space or escape is in
/// it (decoded by acpmux's `this_folder`). `CMUX_PROJECTION_NAMES_MAC_FOLDER=0` leaves it out.
pub fn fsname_for(from: Option<&str>) -> String {
    let off = std::env::var("CMUX_PROJECTION_NAMES_MAC_FOLDER")
        .is_ok_and(|value| matches!(value.as_str(), "0" | "false"));
    let Some(from) = from.filter(|from| {
        !off && !from.is_empty()
            && from.len() <= MAX_FROM_BYTES
            && !from.chars().any(char::is_control)
    }) else {
        return FSNAME.to_owned();
    };
    let mut name = format!("{FSNAME}:");
    for byte in from.bytes() {
        if byte.is_ascii_alphanumeric() || b"/._~+-".contains(&byte) {
            name.push(char::from(byte));
        } else {
            name.push_str(&format!("%{byte:02X}"));
        }
    }
    name
}

/// How long a whole remount waits for an old daemon that still holds an ended head's sync (an
/// overlapping handover) before it leaves that sync to its holder.
#[cfg(target_os = "linux")]
const REOPEN_WAIT: std::time::Duration = std::time::Duration::from_secs(10 * 60);

/// The mount table's source of every projection, alone or before `:` and its Mac folder.
pub const FSNAME: &str = "cmux-projection";
/// The longest Mac folder name a mount carries; a longer one is left out.
const MAX_FROM_BYTES: usize = 1024;

/// Git in a projected folder compares a file's size and whole-second mtime only. The index came
/// from the Mac, so its inode, device, owner and ctime never match this mount's: with git's
/// default checks every `git status` would read every tracked file once, fetching all of them
/// from the Mac (cmuxterm-hq: 1.1 GB and minutes before an agent's first answer, against 3 s).
/// Only this machine's git settings change, never the folder: `~/.gitconfig` includes
/// [`MOUNTS`], which holds one `includeIf "gitdir:<mount>/"` per mount, naming [`STAT`].
mod git_stat {
    use std::io::Write as _;
    use std::path::Path;

    pub(super) const STAT: &str = "git-stat.config";
    pub(super) const MOUNTS: &str = "git-mounts.config";
    const STAT_TEXT: &str = "[core]\n\tcheckStat = minimal\n\ttrustctime = false\n";

    /// Makes `at` (and every repository below it) use [`STAT`]; `dir` is the projections'
    /// state folder, `home` the work user's home.
    ///
    /// `~/.gitconfig` includes [`MOUNTS`], so a torn [`MOUNTS`] (power cut mid-append) breaks
    /// every git command on the machine ("bad config line"). Our two files are therefore
    /// replaced whole, synced, then renamed in ([`replace`]), and [`MOUNTS`] is rebuilt from
    /// its well-formed sections only ([`heal`]).
    pub(super) fn keep(dir: &Path, home: &Path, at: &Path) -> std::io::Result<()> {
        let stat = dir.join(STAT);
        if std::fs::read_to_string(&stat).ok().as_deref() != Some(STAT_TEXT) {
            replace(&stat, STAT_TEXT.as_bytes())?;
        }
        let mounts = dir.join(MOUNTS);
        let known = std::fs::read(&mounts).unwrap_or_default();
        let mut sections = sections(&String::from_utf8_lossy(&known), &stat);
        let section = section(at, &stat);
        if !sections.contains(&section) {
            sections.push(section);
        }
        let text = sections.concat();
        if known != text.as_bytes() {
            replace(&mounts, text.as_bytes())?;
        }
        let global = home.join(".gitconfig");
        let include = include(&mounts);
        let text = std::fs::read_to_string(&global).unwrap_or_default();
        if !text.contains(&include) {
            // Appended, not replaced: `~/.gitconfig` is the person's (often a dotfiles link).
            let lead = if text.is_empty() || text.ends_with('\n') { "" } else { "\n" };
            let mut file = std::fs::OpenOptions::new().create(true).append(true).open(&global)?;
            file.write_all(format!("{lead}{include}").as_bytes())?;
            file.sync_all()?;
        }
        Ok(())
    }

    /// Rewrites `dir`'s [`MOUNTS`] without what it cannot parse (a daemon start: a machine
    /// powered off mid-write gets git back before its next mount). `Ok(false)`: nothing to do.
    pub(super) fn heal(dir: &Path) -> std::io::Result<bool> {
        let mounts = dir.join(MOUNTS);
        let Ok(known) = std::fs::read(&mounts) else { return Ok(false) };
        let text = sections(&String::from_utf8_lossy(&known), &dir.join(STAT)).concat();
        if known == text.as_bytes() {
            return Ok(false);
        }
        replace(&mounts, text.as_bytes())?;
        Ok(true)
    }

    /// The well-formed `includeIf` sections in `text`, each once, in order; a torn tail, NULs
    /// or any other line is dropped.
    fn sections(text: &str, stat: &Path) -> Vec<String> {
        let path = format!("\tpath = {}", stat.display());
        let lines: Vec<&str> = text.split('\n').collect();
        let mut kept: Vec<String> = Vec::new();
        for pair in lines.windows(2) {
            let [head, next] = pair else {
                continue;
            };
            let Some(at) = head
                .strip_prefix("[includeIf \"gitdir:")
                .and_then(|rest| rest.strip_suffix("/\"]"))
            else {
                continue;
            };
            if *next != path || at.is_empty() || at.contains(['"', '\\', '\0']) {
                continue;
            }
            // A whole path line whose newline never reached the disk still counts.
            let section = section(Path::new(at), stat);
            if !kept.contains(&section) {
                kept.push(section);
            }
        }
        kept
    }

    /// Writes `to` whole or not at all: a synced temp file renamed over it, then the folder
    /// synced, so a power cut leaves the old file or the new one, never a torn one.
    fn replace(to: &Path, bytes: &[u8]) -> std::io::Result<()> {
        let mut name = to.file_name().unwrap_or_default().to_owned();
        name.push(format!(".{}.new", std::process::id()));
        let temp = to.with_file_name(name);
        let written = (|| {
            let mut file = std::fs::File::create(&temp)?;
            if let Ok(meta) = std::fs::metadata(to) {
                file.set_permissions(meta.permissions())?;
            }
            file.write_all(bytes)?;
            file.sync_all()?;
            std::fs::rename(&temp, to)
        })();
        if written.is_err() {
            let _ = std::fs::remove_file(&temp);
        }
        written?;
        if let Some(parent) = to.parent().filter(|parent| !parent.as_os_str().is_empty()) {
            std::fs::File::open(parent)?.sync_all()?;
        }
        Ok(())
    }

    /// The `includeIf` for `at`: git adds `**` after a trailing `/`, so it holds below `at` too.
    pub(super) fn section(at: &Path, stat: &Path) -> String {
        format!("[includeIf \"gitdir:{}/\"]\n\tpath = {}\n", at.display(), stat.display())
    }

    pub(super) fn include(mounts: &Path) -> String {
        format!("[include]\n\tpath = {}\n", mounts.display())
    }
}

/// FNV-1a of the manifest's bytes: which manifest a mount serves.
fn fnv(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325, |hash, byte| {
        (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3)
    })
}

#[cfg(test)]
#[path = "projection_tests.rs"]
mod tests;
