//! Part of `transfer.rs`. Live migration, the client's half (`hub/transfer_live.rs` is the
//! daemons'): the chat's history is copied to the target in rounds while it keeps taking turns,
//! each round only what the target does not hold yet, compressed, and the freeze moves only
//! what the last round left.
//!
//! 2026-11-22: a move of a 7.26 GB coordinator chat over a ~96 KB/s relay froze it for the
//! whole copy (708 MB in 47 min, about 6 h to go). Now:
//!
//! 1. Round one stages the whole prefix with no freeze (`transfer_prepare`, `transfer_stage
//!    {resume: true}`, pages). A target that holds an unfinished stage of the chat (a move begun
//!    before whose client went away) says what it holds, and the pages go on from there once the
//!    source's digest of the same bytes agrees (`transfer_digest`).
//! 2. Each later round prepares again and sends only what came since, until a round sends at most
//!    [`SMALL_ROUND`] or [`MAX_ROUNDS`] are done. Then the stage is finished (indexed) and the
//!    freeze (`transfer_begin {prepareId, afterSeq}`) moves only what followed.
//! 3. Pages to a target that lists `transfer-live-v1` go zstd-compressed (an event log is about
//!    10x smaller), at [`PAGE`] bytes a request. Each page's level is picked from the event-log
//!    curve and what the copy has measured so far: this machine's compressor and the link
//!    (`cmux_bytes::serial::Climb`). A LAN keeps a fast level; a slow relay gets a stronger one
//!    (level 12 at 96 KB/s, about 14 % fewer seconds than level 3 on the 2026-11-22 chat).
//!    `ACPMUX_MOVE_ZSTD_LEVEL=N` pins one level. What the climb learned is kept per link class
//!    when the copy ends (`move_levels.rs`), and the next copy over it, the freeze's included,
//!    starts from there instead of level 3: `zstd 12 learned` on its line.
//! 4. Every few seconds the client tells the source where the move is (`transfer_progress`,
//!    `session info`'s `move:` line) and prints it.
//! 5. A copy whose estimate is past the move's bound (`Live::max_copy`, from `session move`'s
//!    placement) stops with [`SLOW`]: the stage stays, so the move begun again goes on from it.

use super::*;
#[path = "move_levels.rs"]
pub(crate) mod move_levels;

use crate::no_panic::LockExt as _;
use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use futures::stream::{FuturesUnordered, StreamExt as _};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Mutex as StdMutex;
use std::time::{Duration, Instant};

/// A round that sent at most this many bytes is the last before the freeze.
pub(super) const SMALL_ROUND: u64 = 8 << 20;
/// The most rounds before the freeze, however much each sends.
pub(super) const MAX_ROUNDS: u32 = 6;
/// The bytes a page asks the source for (its `MAX_PAGE`).
pub(super) const PAGE: u64 = 4 << 20;
/// Concurrent in-flight distinct files during `page_files` and `resume_offsets`. Well below the
/// daemon's per-connection `REQUEST_WORK_LIMIT` (64), while collapsing N * RTT across bundle files.
const FILE_PIPELINE: usize = 8;
/// Offload zstd compression to a blocking thread once a page reaches this size so Tokio I/O
/// workers stay free to drive sibling pipelined RPCs.
const OFFLOAD_COMPRESS_OVER: usize = 64 << 10;
/// Short ceiling for best-effort `_acpmux/transfer_progress` updates so a wedged link never
/// stalls a pipeline slot for `PAGE_WAIT` (120s).
const PROGRESS_TIMEOUT: Duration = Duration::from_secs(5);
/// zstd's level for the first page, before anything is measured: fast, and about 10x on an
/// event log.
const START_LEVEL: i32 = 3;

/// A pinned page level (`ACPMUX_MOVE_ZSTD_LEVEL`, 1 to 19), for comparing levels by hand.
fn pinned_level() -> Option<i32> {
    std::env::var("ACPMUX_MOVE_ZSTD_LEVEL")
        .ok()?
        .trim()
        .parse()
        .ok()
        .filter(|l| (1..=19).contains(l))
}
/// How often the source hears where the move is, and the console with it.
const REPORT_EVERY: Duration = Duration::from_secs(3);
/// The error code of a copy that would take longer than the move's bound.
pub(super) const SLOW: &str = "transfer.slow";
/// A chat whose log is past this is never copied whole inside a freeze: with no pre-copy the
/// move is refused instead (the incident's freeze was the whole copy).
pub(super) const WHOLE_FREEZE_LIMIT: u64 = 256 << 20;

/// What a move's copy may do and where its progress goes.
#[derive(Clone, Default)]
pub(crate) struct Live {
    /// Stop a copy whose estimate is past this (`SLOW`); `None`: no bound.
    pub max_copy: Option<Duration>,
    /// Where the target is, for the progress line (`lane-vm-7`).
    pub target: String,
    /// Print progress to stderr.
    pub verbose: bool,
}

/// Whether a daemon's `initialize` or `_acpmux/status` reply lists capability `id`.
pub(super) fn lists(reply: &Value, pointer: &str, id: &str) -> bool {
    let ids = reply.pointer(pointer).and_then(Value::as_array);
    ids.is_some_and(|ids| ids.iter().any(|x| x == id))
}

/// A move's copy, as it goes: how it pages and how far it is.
pub(super) struct Pager {
    session: String,
    live: Live,
    /// The target takes zstd pages.
    zstd: bool,
    /// Each page's zstd level, climbed on what the copy measures.
    climb: cmux_bytes::serial::Climb,
    /// The target's link class and its kind (`move_levels.rs`), where the climb's result is kept.
    link: (String, &'static str),
    pinned: Option<i32>,
    /// `pre-copy` or `freeze`.
    pub phase: &'static str,
    pub round: u32,
    /// Bytes of the files this round pages (their size), and how many it sent or found held.
    pub total: u64,
    pub done: u64,
    /// Bytes this round sent, as the files hold them and as they went.
    pub sent: u64,
    pub wire: u64,
    started: Instant,
    round_started: Instant,
    last_report: Option<Instant>,
}

impl Pager {
    /// A copy to the target `reach` takes: its climb starts from what the last copy over the
    /// same link class learned, else at [`START_LEVEL`].
    pub(super) fn new(session: &str, live: Live, zstd: bool, reach: Option<&Reach>) -> Self {
        use cmux_bytes::serial::{Climb, EVENT_LOG};
        let link = move_levels::class_of(reach);
        let learned = zstd.then(|| move_levels::recall(&link.0, link.1)).flatten();
        let climb = match learned {
            Some(l) => Climb::resume(EVENT_LOG, l),
            None => Climb::new(EVENT_LOG, START_LEVEL),
        };
        Self {
            session: session.to_owned(),
            live,
            zstd,
            climb,
            link,
            pinned: pinned_level(),
            phase: "pre-copy",
            round: 0,
            total: 0,
            done: 0,
            sent: 0,
            wire: 0,
            started: Instant::now(),
            round_started: Instant::now(),
            last_report: None,
        }
    }

    /// A new round over `manifest`'s files.
    pub(super) fn begin_round(&mut self, phase: &'static str, manifest: &Value) {
        self.phase = phase;
        self.round += 1;
        self.total = files_bytes(manifest);
        (self.done, self.sent, self.wire) = (0, 0, 0);
        self.round_started = Instant::now();
    }

    /// Bytes a second this round has sent, as the files hold them.
    fn rate(&self) -> Option<f64> {
        let secs = self.round_started.elapsed().as_secs_f64();
        (secs >= 1.0 && self.sent > 0).then(|| self.sent as f64 / secs)
    }

    /// Seconds this round has left at its rate so far.
    fn eta(&self) -> Option<f64> {
        self.rate().map(|r| self.total.saturating_sub(self.done) as f64 / r)
    }

    /// The report the source shows in `session info`.
    pub(super) fn report(&self) -> Value {
        let mut r = json!({"sessionId": self.session, "phase": self.phase, "round": self.round,
                           "totalBytes": self.total, "doneBytes": self.done,
                           "sentBytes": self.sent, "wireBytes": self.wire,
                           "elapsedMs": self.started.elapsed().as_millis() as u64,
                           "target": self.live.target});
        if let Some(rate) = self.rate() {
            r.set("bytesPerSec", json!(rate.round() as u64));
        }
        if let Some(eta) = self.eta() {
            r.set("etaSecs", json!(eta.round() as u64));
        }
        if self.zstd {
            r.set("zstdLevel", json!(self.level()));
            if self.pinned.is_none()
                && let Some(from) = self.climb.resumed()
            {
                r.set("zstdLearned", json!(from));
                r.set("linkClass", json!(self.link.0));
            }
            if let Some(link) = self.climb.link() {
                r.set("linkBytesPerSec", json!(link.round() as u64));
            }
        }
        r
    }

    /// Returns the progress report and any [`SLOW`] bound refusal when a report is due, without
    /// performing I/O (safe to call under a short synchronous lock).
    fn take_due_report(&mut self, now: bool) -> Option<(Value, Option<anyhow::Error>)> {
        if !now && self.last_report.is_some_and(|t| t.elapsed() < REPORT_EVERY) {
            return None;
        }
        self.last_report = Some(Instant::now());
        let report = self.report();
        let slow = if let (Some(bound), Some(eta)) = (self.live.max_copy, self.eta())
            && self.round_started.elapsed() >= Duration::from_secs(20)
            && eta > bound.as_secs_f64()
        {
            Some(anyhow::anyhow!(
                "{SLOW}: copying {} to {} would take about {} more at {}/s, over this move's \
                 {} bound; the chat kept running, and what was copied stays there for the move \
                 begun again (pass --slow-ok to wait it out, or pick a better-connected machine)",
                mb(self.total.saturating_sub(self.done)),
                self.live.target,
                duration_text(eta),
                mb(self.rate().unwrap_or(0.0) as u64),
                duration_text(bound.as_secs_f64())
            ))
        } else {
            None
        };
        Some((report, slow))
    }

    /// Tells the source (and the console) where the move is, at most every [`REPORT_EVERY`]
    /// unless `now`; refuses with [`SLOW`] once the estimate is past the move's bound.
    pub(super) async fn tick(&mut self, src: &mut MoveEnd<'_>, now: bool) -> Result<()> {
        let Some((report, slow)) = self.take_due_report(now) else {
            return Ok(());
        };
        // An older source has no progress to show: the move goes on all the same.
        let _ = src.request("_acpmux/transfer_progress", report.clone()).await;
        if self.live.verbose {
            eprintln!("move: {}", progress_text(&report));
        }
        match slow {
            Some(err) => Err(err),
            None => Ok(()),
        }
    }

    /// The zstd level the next page goes at.
    pub(super) fn level(&self) -> i32 {
        self.pinned.unwrap_or_else(|| self.climb.level())
    }

    /// The copy is over (done, refused as too slow, or failed): what its climb learned is kept
    /// for the next copy over the same link class (not a pinned level's: that is a by-hand A/B,
    /// not a measurement of the best).
    fn keep_learned(&self) {
        if !self.zstd || self.pinned.is_some() {
            return;
        }
        let Some(learned) = self.climb.learned() else { return };
        let now_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_millis() as u64);
        move_levels::keep(&self.link.0, self.link.1, learned, now_ms);
        if self.live.verbose {
            eprintln!(
                "move: learned zstd {} for {} (link {}/s)",
                learned.level,
                self.link.0,
                mb(learned.link as u64)
            );
        }
    }

    /// The move is over: its report goes.
    pub(super) async fn done(&self, src: &mut MoveEnd<'_>) {
        let report = json!({"sessionId": self.session, "phase": "done"});
        let _ = src.request("_acpmux/transfer_progress", report).await;
    }
}

impl Drop for Pager {
    fn drop(&mut self) {
        self.keep_learned();
    }
}

/// The bytes of the files a manifest lists.
fn files_bytes(manifest: &Value) -> u64 {
    manifest
        .get("files")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|f| f.get("size").and_then(Value::as_u64))
        .sum()
}

/// Per-file paging state across reconnect waves.
struct FileState {
    path: String,
    size: u64,
    offset: u64,
    done: bool,
}

/// One page read from `src` and optionally zstd-compressed, ready for `_acpmux/transfer_write`.
struct PreparedPage {
    offset: u64,
    next: u64,
    eof: bool,
    write: Value,
    wire: u64,
    measured: Option<(u64, f64)>,
}

enum PageSide {
    Src,
    Dst,
}

enum PageErr {
    Dropped { side: PageSide, error: anyhow::Error },
    Fatal(anyhow::Error),
}

#[allow(clippy::too_many_arguments)]
async fn read_and_prepare(
    src: &MoveEnd<'_>,
    transfer_id: &Value,
    receive_id: &Value,
    path: &str,
    offset: u64,
    epoch: Option<u64>,
    zstd: bool,
    level: i32,
) -> Result<PreparedPage, PageErr> {
    let mut read =
        json!({"transferId": transfer_id, "path": path, "offset": offset, "limit": PAGE});
    let read = stamped(&mut read, epoch);
    let page = src.call_once("_acpmux/transfer_read", read, Wait::Page).await.map_err(|error| {
        if super::move_end::dropped(&error) {
            PageErr::Dropped { side: PageSide::Src, error }
        } else {
            PageErr::Fatal(error)
        }
    })?;
    let next = page
        .get("next")
        .and_then(Value::as_u64)
        .ok_or_else(|| PageErr::Fatal(anyhow!("transfer_read: no next")))?;
    let eof = page.get("eof") == Some(&Value::Bool(true));
    let data = page.get("data").and_then(Value::as_str).unwrap_or_default();
    let mut write = json!({"receiveId": receive_id, "path": path, "offset": offset});
    let mut measured = None;
    let wire = if zstd && !data.is_empty() {
        let raw =
            BASE64.decode(data).map_err(|e| PageErr::Fatal(anyhow!("transfer_read: data: {e}")))?;
        let raw_len = raw.len() as u64;
        let started = Instant::now();
        let packed = if raw.len() >= OFFLOAD_COMPRESS_OVER {
            tokio::task::spawn_blocking(move || zstd::bulk::compress(&raw, level))
                .await
                .map_err(|e| PageErr::Fatal(anyhow!("transfer zstd worker failed: {e}")))?
                .map_err(|e| PageErr::Fatal(anyhow::Error::from(e)))?
        } else {
            zstd::bulk::compress(&raw, level).map_err(|e| PageErr::Fatal(anyhow::Error::from(e)))?
        };
        measured = Some((raw_len, started.elapsed().as_secs_f64()));
        write.set("encoding", json!("zstd"));
        let packed = BASE64.encode(packed);
        let len = packed.len() as u64;
        write.set("data", json!(packed));
        len
    } else {
        write.set("data", json!(data));
        data.len() as u64
    };
    let write = stamped(&mut write, epoch);
    Ok(PreparedPage { offset, next, eof, write, wire, measured })
}

async fn write_prepared(dst: &MoveEnd<'_>, write: Value) -> Result<f64, PageErr> {
    let sending = Instant::now();
    dst.call_once("_acpmux/transfer_write", write, Wait::Page).await.map_err(|error| {
        if super::move_end::dropped(&error) {
            PageErr::Dropped { side: PageSide::Dst, error }
        } else {
            PageErr::Fatal(error)
        }
    })?;
    Ok(sending.elapsed().as_secs_f64())
}

/// Pages one file in strict offset order, overlapping `src` read + compression of page `k + 1`
/// with `dst`'s `transfer_write` of page `k` on multi-page files.
#[allow(clippy::too_many_arguments)]
async fn page_one_file(
    src: &MoveEnd<'_>,
    dst: &MoveEnd<'_>,
    transfer_id: &Value,
    receive_id: &Value,
    epoch: Option<u64>,
    pager: &StdMutex<&mut Pager>,
    file: &mut FileState,
) -> Result<(), PageErr> {
    let (zstd, level) = {
        let p = pager.lock_or_recover();
        (p.zstd, p.level())
    };
    let mut current =
        read_and_prepare(src, transfer_id, receive_id, &file.path, file.offset, epoch, zstd, level)
            .await?;
    loop {
        let prefetch_offset = (!current.eof
            && current.next > current.offset
            && (file.size == 0 || current.next < file.size))
            .then_some(current.next);
        let (sent, prefetched) = if let Some(pf_offset) = prefetch_offset {
            let pf_level = pager.lock_or_recover().level();
            let (sent, next_page) = tokio::join!(
                write_prepared(dst, current.write),
                read_and_prepare(
                    src,
                    transfer_id,
                    receive_id,
                    &file.path,
                    pf_offset,
                    epoch,
                    zstd,
                    pf_level,
                ),
            );
            (sent, Some(next_page))
        } else {
            (write_prepared(dst, current.write).await, None)
        };
        match sent {
            Ok(send_secs) => {
                let moved = current.next.saturating_sub(current.offset);
                let (due, verbose) = {
                    let mut p = pager.lock_or_recover();
                    if let Some((raw, compress_secs)) = current.measured {
                        p.climb.observe(raw, current.wire, compress_secs, send_secs);
                    }
                    p.done = p.done.saturating_add(moved);
                    p.sent = p.sent.saturating_add(moved);
                    p.wire = p.wire.saturating_add(current.wire);
                    (p.take_due_report(false), p.live.verbose)
                };
                file.offset = current.next;
                if let Some((report, slow)) = due {
                    let _ = tokio::time::timeout(
                        PROGRESS_TIMEOUT,
                        src.call_once("_acpmux/transfer_progress", report.clone(), Wait::Page),
                    )
                    .await;
                    if verbose {
                        eprintln!("move: {}", progress_text(&report));
                    }
                    if let Some(err) = slow {
                        return Err(PageErr::Fatal(err));
                    }
                }
                if current.eof {
                    file.done = true;
                    return Ok(());
                }
                current = match prefetched {
                    Some(res) => res?,
                    None => {
                        let next_level = pager.lock_or_recover().level();
                        read_and_prepare(
                            src,
                            transfer_id,
                            receive_id,
                            &file.path,
                            file.offset,
                            epoch,
                            zstd,
                            next_level,
                        )
                        .await?
                    }
                };
            }
            Err(PageErr::Fatal(e)) => {
                // A page the target took whose answer was lost (its daemon was swapped), or one
                // it holds more of: discard any prefetched page and resume from what it holds.
                match held_after(&e).filter(|held| *held <= file.size && *held != file.offset) {
                    Some(held) => {
                        {
                            let mut p = pager.lock_or_recover();
                            p.done = p.done.saturating_sub(file.offset).saturating_add(held);
                        }
                        file.offset = held;
                        if held == file.size && file.size > 0 {
                            file.done = true;
                            return Ok(());
                        }
                        let next_level = pager.lock_or_recover().level();
                        current = read_and_prepare(
                            src,
                            transfer_id,
                            receive_id,
                            &file.path,
                            file.offset,
                            epoch,
                            zstd,
                            next_level,
                        )
                        .await?;
                    }
                    None => return Err(PageErr::Fatal(e)),
                }
            }
            Err(dropped @ PageErr::Dropped { .. }) => return Err(dropped),
        }
    }
}

/// Pages every file `manifest` lists from `src`'s `transfer_id` into `receive_id` on `dst`,
/// each from its offset in `from` (what a resumed stage holds), compressed for a target that
/// takes it. Distinct files are pipelined concurrently (up to [`FILE_PIPELINE`]), and multi-page
/// files overlap reading/compressing the next page with writing the current one while preserving
/// strict in-order writes per file.
#[allow(clippy::too_many_arguments)]
pub(super) async fn page_files(
    src: &mut MoveEnd<'_>,
    dst: &mut MoveEnd<'_>,
    manifest: &Value,
    transfer_id: &Value,
    receive_id: &Value,
    epoch: Option<u64>,
    from: &HashMap<String, u64>,
    pager: &mut Pager,
) -> Result<()> {
    let raw_files = manifest.get("files").and_then(Value::as_array).cloned().unwrap_or_default();
    let mut seen = HashSet::with_capacity(raw_files.len());
    let mut unique_paths = true;
    let mut states = Vec::with_capacity(raw_files.len());
    for file in &raw_files {
        let path = file.get("path").and_then(Value::as_str).unwrap_or_default();
        let size = file.get("size").and_then(Value::as_u64).unwrap_or(0);
        let offset = from.get(path).copied().unwrap_or(0).min(size);
        pager.done = pager.done.saturating_add(offset);
        if !seen.insert(path.to_owned()) {
            unique_paths = false;
        }
        let done = offset == size && size > 0;
        if !done {
            states.push(FileState { path: path.to_owned(), size, offset, done: false });
        }
    }
    let concurrency = if unique_paths { FILE_PIPELINE } else { 1 };
    let pager = StdMutex::new(pager);
    let mut queue: VecDeque<FileState> = states.into();
    while !queue.is_empty() {
        let src_ref: &MoveEnd<'_> = &*src;
        let dst_ref: &MoveEnd<'_> = &*dst;
        let pager_ref = &pager;
        let mut in_flight = FuturesUnordered::new();
        let mut next_states = VecDeque::new();
        let mut src_drop: Option<anyhow::Error> = None;
        let mut dst_drop: Option<anyhow::Error> = None;
        let spawn_file = |mut file: FileState| async move {
            let res = page_one_file(
                src_ref,
                dst_ref,
                transfer_id,
                receive_id,
                epoch,
                pager_ref,
                &mut file,
            )
            .await;
            (file, res)
        };
        while in_flight.len() < concurrency
            && let Some(file) = queue.pop_front()
        {
            in_flight.push(spawn_file(file));
        }
        while let Some((file, res)) = in_flight.next().await {
            match res {
                Ok(()) => {}
                Err(PageErr::Fatal(e)) => {
                    // Fail fast: dropping `in_flight` cancels active sibling RPCs immediately and
                    // avoids launching queued files.
                    drop(in_flight);
                    return Err(e);
                }
                Err(PageErr::Dropped { side, error }) => {
                    next_states.push_back(file);
                    match side {
                        PageSide::Src if src_drop.is_none() => src_drop = Some(error),
                        PageSide::Dst if dst_drop.is_none() => dst_drop = Some(error),
                        _ => {}
                    }
                }
            }
            // Stop feeding new files once either transport drops; drain only active futures.
            if src_drop.is_none()
                && dst_drop.is_none()
                && let Some(file) = queue.pop_front()
            {
                in_flight.push(spawn_file(file));
            }
        }
        drop(in_flight);
        next_states.append(&mut queue);
        if let Some(e) = src_drop {
            src.recover_drop(e).await?;
        }
        if let Some(e) = dst_drop {
            dst.recover_drop(e).await?;
        }
        queue = next_states;
    }
    Ok(())
}

/// The size a target's `transfer.offset` refusal says it holds of the file.
fn held_after(e: &anyhow::Error) -> Option<u64> {
    let rpc = e.chain().find_map(|c| c.downcast_ref::<crate::client::DaemonError>())?;
    if !rpc.0.message.starts_with("transfer.offset") {
        return None;
    }
    rpc.0.data.as_ref()?.get("size")?.as_u64()
}

/// `params` with the move's `epoch`, when it has one (a prepare's pages carry none).
pub(super) fn stamped(params: &mut Value, epoch: Option<u64>) -> Value {
    if let Some(epoch) = epoch {
        params.set("epoch", json!(epoch));
    }
    params.take()
}

/// Where pages start when the target already holds part of the files (`have` in a resumed
/// stage's answer, or in a receive seeded from a stage's native files): each file it holds, at
/// what it holds, once the source's digest of the same bytes of its `transfer_id` (a prepare or
/// a move) agrees; from zero (the target writes it again) when it does not or the source cannot
/// say.
pub(super) async fn resume_offsets(
    src: &mut MoveEnd<'_>,
    prepare_id: &str,
    stage: &Value,
) -> HashMap<String, u64> {
    let mut queue: VecDeque<(String, u64, String)> = stage
        .get("have")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|held| {
            let path = held.get("path").and_then(Value::as_str)?.to_owned();
            let bytes = held.get("bytes").and_then(Value::as_u64)?;
            let sha = held.get("sha256").and_then(Value::as_str)?.to_owned();
            Some((path, bytes, sha))
        })
        .collect();
    let mut from = HashMap::with_capacity(queue.len());
    while !queue.is_empty() {
        let src_ref: &MoveEnd<'_> = &*src;
        let mut in_flight = FuturesUnordered::new();
        let mut retry_later = VecDeque::new();
        let mut dropped_err: Option<anyhow::Error> = None;
        let spawn_digest = |item: (String, u64, String)| async move {
            let asked = json!({"transferId": prepare_id, "path": &item.0, "length": item.1});
            let res = src_ref.call_once("_acpmux/transfer_digest", asked, Wait::Finish).await;
            (item, res)
        };
        while in_flight.len() < FILE_PIPELINE
            && let Some(item) = queue.pop_front()
        {
            in_flight.push(spawn_digest(item));
        }
        while let Some(((path, bytes, sha), res)) = in_flight.next().await {
            match res {
                Ok(theirs) => {
                    let same = theirs.get("sha256").and_then(Value::as_str);
                    from.insert(path, if same == Some(sha.as_str()) { bytes } else { 0 });
                }
                Err(err) if super::move_end::dropped(&err) && src_ref.reach().is_some() => {
                    retry_later.push_back((path, bytes, sha));
                    if dropped_err.is_none() {
                        dropped_err = Some(err);
                    }
                }
                Err(_) => {
                    from.insert(path, 0);
                }
            }
            if dropped_err.is_none()
                && let Some(item) = queue.pop_front()
            {
                in_flight.push(spawn_digest(item));
            }
        }
        drop(in_flight);
        if let Some(err) = dropped_err {
            retry_later.append(&mut queue);
            if src.recover_drop(err).await.is_err() {
                for (path, _, _) in retry_later {
                    from.insert(path, 0);
                }
                break;
            }
            queue = retry_later;
        }
    }
    from
}

fn mb(bytes: u64) -> String {
    let b = bytes as f64;
    if b >= 1e9 {
        format!("{:.2} GB", b / 1e9)
    } else if b >= 1e6 {
        format!("{:.1} MB", b / 1e6)
    } else {
        format!("{:.0} KB", b / 1e3)
    }
}

/// `2h 05m`, `14m 03s`, `9s`.
pub(crate) fn duration_text(secs: f64) -> String {
    let s = secs.max(0.0).round() as u64;
    match (s / 3600, (s % 3600) / 60, s % 60) {
        (0, 0, s) => format!("{s}s"),
        (0, m, s) => format!("{m}m {s:02}s"),
        (h, m, _) => format!("{h}h {m:02}m"),
    }
}

/// One line for a progress report: `pre-copy round 1 to HOST: 120.3 MB of 6.80 GB (wire 12.1 MB,
/// 1.0 MB/s), about 1h 52m left`.
pub(crate) fn progress_text(r: &Value) -> String {
    let n = |k: &str| r.get(k).and_then(Value::as_u64).unwrap_or(0);
    let phase = r.get("phase").and_then(Value::as_str).unwrap_or("?");
    let target = r.get("target").and_then(Value::as_str).filter(|t| !t.is_empty());
    let to = target.map(|t| format!(" to {t}")).unwrap_or_default();
    let mut line = format!(
        "{phase} round {}{to}: {} of {} (wire {}",
        n("round"),
        mb(n("doneBytes")),
        mb(n("totalBytes")),
        mb(n("wireBytes"))
    );
    if let Some(rate) = r.get("bytesPerSec").and_then(Value::as_u64) {
        line.push_str(&format!(", {}/s", mb(rate)));
    }
    if let Some(level) = r.get("zstdLevel").and_then(Value::as_u64) {
        line.push_str(&format!(", zstd {level}"));
        if let Some(from) = r.get("zstdLearned").and_then(Value::as_u64) {
            let class = r.get("linkClass").and_then(Value::as_str).unwrap_or("this link");
            line.push_str(&format!(" (learned {from} on {class})"));
        }
    }
    line.push(')');
    if let Some(eta) = r.get("etaSecs").and_then(Value::as_u64) {
        line.push_str(&format!(", about {} left", duration_text(eta as f64)));
    }
    line
}

/// `session info`'s `move:` line for a move whose target has not said whether it took the
/// chat (`moveUndecided`): since when, and once the chat is offered back, how to take it.
pub(crate) fn move_undecided_line(info: &Value, now_ms: u64) -> Option<String> {
    let u = info.get("moveUndecided").filter(|u| u.is_object())?;
    let since = u.get("since").and_then(Value::as_u64)?;
    let ago = duration_text(now_ms.saturating_sub(since) as f64 / 1000.0);
    let id = info.get("sessionId").and_then(Value::as_str).unwrap_or("CHAT");
    Some(if u.get("offeredAt").and_then(Value::as_u64).is_some() {
        format!(
            "move:      undecided: its target has not answered for {ago}; take the chat back \
             here with `acpmux session move --abort --take-back {id}`"
        )
    } else {
        format!("move:      undecided: its target has not answered for {ago}; still asking")
    })
}

/// `session info`'s `move:` line, while a move of the chat reports.
pub(crate) fn move_progress_line(info: &Value) -> Option<String> {
    let r = info.get("moveProgress").filter(|r| r.is_object())?;
    Some(format!("move:      {}", progress_text(r)))
}

#[cfg(all(test, acpmux_tests_cli))]
#[path = "transfer_live_tests.rs"]
mod tests;
