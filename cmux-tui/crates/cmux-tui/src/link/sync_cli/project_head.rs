//! Two projection dials, each answering reads in its own manifest's index space.

use std::io::BufReader;
use std::net::Shutdown;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::bail;
use serde_json::{Value, json};

use super::super::base;
use super::build::{self, BuiltProjection};
use super::cache;
use super::registry;
use super::snapshot::Snapshot;
use super::{
    CarryFiles, GIVE_UP_AFTER, Offer, code, dial, elapsed_ms, note_failure, ok, packs, print_ready,
    ready_timing, record_listing, redial, retry_wait, serve_full, serve_reads, serving_identity,
    stamp_ready, supports,
};

/// The head: the root's own entries and its folders, and the harness folders' files (`.claude`,
/// `.codex`, ...), which an agent reads as it starts.
pub(super) fn list_head(folder: &Path) -> anyhow::Result<BuiltProjection> {
    build::build(folder, true, &[], None, false)
}

/// The whole folder as the copy lists it, the carry files too, and the head's folders, so it holds
/// every entry the head mounted (`projection.extend_not_superset`). Reuses the shared per-folder
/// projection cache (single-flight locked) when fresh, and defers any cache write until after
/// `extend`, Bring Back base commit, and listing registration finish.
pub(super) fn list_full(
    folder: &Path,
    dirs: &[String],
    want_base: bool,
) -> anyhow::Result<(BuiltProjection, Option<CarryFiles>, Option<cache::PendingPersist>)> {
    let (built, carry, cached, pending) =
        cache::load_or_build(folder, dirs, want_base, None, false)?;
    if cached {
        eprintln!(
            "cmux link project: cache hit {}",
            json!({
                "entries": built.entries,
                "manifest_bytes": built.snapshot.len(),
            })
        );
    }
    Ok((built, carry, pending))
}

/// The start has already consumed the server's one stdout reply.
#[derive(Debug)]
pub(super) struct AfterHeadReady(String);

impl std::fmt::Display for AfterHeadReady {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "cannot finish projecting {} after the head mounted", self.0)
    }
}

pub(super) fn serve_head(
    socket: &Path,
    machine: &str,
    name: &str,
    at: &str,
    folder: &Path,
    started: Instant,
) -> anyhow::Result<Value> {
    let BuiltProjection {
        catalog: head_catalog,
        snapshot: head_snapshot,
        dirs: head_dirs,
        entries: head_entries,
        kept_count: head_kept,
        ..
    } = list_head(folder)?;
    let listed_ms = elapsed_ms(started);
    let encoded_ms = listed_ms;
    let head_bytes = head_snapshot.len();
    let (reader, mut answer) = dial(socket, name, at, Some(&head_snapshot), Offer::Head, false)?;
    drop(head_snapshot);
    if !ok(&answer) {
        return Ok(answer);
    }
    let packed = packs(&answer);
    let close_head = reader.get_ref().try_clone()?;
    let slot = registry::slot_key(machine, at, name);
    let _lock = registry::hold_lock(&slot);
    if let Some(data) = answer.get_mut("data").and_then(Value::as_object_mut) {
        data.insert("head_entries".into(), json!(head_entries));
        data.insert("head_ms".into(), json!(elapsed_ms(started)));
    }
    let timing = ready_timing(
        head_entries,
        listed_ms,
        encoded_ms,
        head_bytes,
        elapsed_ms(started),
        answer.pointer("/data/mount_ms").and_then(Value::as_u64),
    );
    stamp_ready(&mut answer, timing, head_kept);
    print_ready(&answer);

    let prepared = std::thread::scope(|scope| {
        scope.spawn(|| serve_reads(reader, &head_catalog, packed));
        let result = (|| -> anyhow::Result<_> {
            let want_base = !base::kept(folder, at);
            let (mut full, carry, pending_cache) = list_full(folder, &head_dirs, want_base)?;
            let stream = extend(socket, name, at, &full.snapshot)?;
            eprintln!(
                "cmux link project: whole folder {}",
                json!({
                    "entries": full.entries,
                    "manifest_bytes": full.snapshot.len(),
                    "full_ms": elapsed_ms(started),
                })
            );
            if let Some(base_stage) = full.base_stage.take()
                && let Err(error) = base_stage.commit(folder, at)
            {
                eprintln!("cmux link project: no base for Bring Back: {error:#}");
            }
            record_listing(Some(machine), name, at, folder, &full.snapshot);
            if let Some(pending) = pending_cache {
                pending.commit(&full, carry.as_ref().map(|c| c.folder.as_path()));
            }
            Ok((full, carry, stream))
        })();
        let _ = close_head.shutdown(Shutdown::Both);
        result
    });
    drop(close_head);
    drop(head_catalog);
    let (full, _carry, stream) = prepared.map_err(|error| {
        end_at_head(socket, name, &head_only_reason(&error));
        error.context(AfterHeadReady(at.to_owned()))
    })?;
    serve_full(
        socket,
        name,
        at,
        folder,
        &full.snapshot,
        &full.catalog,
        full.hot_newest,
        (stream, packed),
    );
    Ok(Value::Null)
}

/// The most characters of a [`head_only_line`]'s reason: the agent reads it in a notice.
const REASON_CHARS: usize = 300;

/// Why the whole folder will not come, for the agent: the error's chain on one line, cut at
/// [`REASON_CHARS`].
pub(super) fn head_only_reason(error: &anyhow::Error) -> String {
    let text = format!("{error:#}").split_whitespace().collect::<Vec<_>>().join(" ");
    match text.char_indices().nth(REASON_CHARS) {
        Some((cut, _)) => format!("{}...", text.get(..cut).unwrap_or(&text)),
        None => text,
    }
}

/// The `projection.head_only` dial's line for projection `name`.
pub(super) fn head_only_line(name: &str, reason: &str) -> Value {
    json!({"cmd": cmux_tui_core::projection::HEAD_ONLY, "name": name, "reason": reason})
}

/// Tells the machine that the head mount `name` will get no extend, when it serves
/// `projection-head-only-v1`.
fn end_at_head(socket: &Path, name: &str, reason: &str) {
    use cmux_tui_core::projection::PROJECTION_HEAD_ONLY_CAPABILITY;
    if !serving_identity(socket).is_some_and(|id| supports(&id, PROJECTION_HEAD_ONLY_CAPABILITY)) {
        return;
    }
    let line = head_only_line(name, reason);
    match super::super::project_back::dial_answer_within(socket, &line, HEAD_ONLY_WAIT) {
        Ok(Ok(_)) => eprintln!("cmux link project: the machine goes on with the head: {reason}"),
        Ok(Err(answer)) => eprintln!("cmux link project: the machine refused head_only: {answer}"),
        Err(error) => {
            eprintln!("cmux link project: head_only did not reach the machine: {error:#}");
        }
    }
}

const HEAD_ONLY_WAIT: Duration = Duration::from_secs(10);

fn extend(
    socket: &Path,
    name: &str,
    at: &str,
    snap: &Snapshot,
) -> anyhow::Result<BufReader<UnixStream>> {
    let began = Instant::now();
    let mut backoff = Duration::from_millis(200);
    let mut last_error = None;
    let mut offer = Offer::Extend;
    loop {
        let (dialed, quiet) = redial(socket, name, at, Some(snap), offer);
        match dialed {
            Ok((reader, answer)) if ok(&answer) => {
                if let Some(ms) = answer.pointer("/data/extend_ms").and_then(Value::as_u64) {
                    eprintln!("cmux link project: {at} extended: extend_ms={ms}");
                }
                return Ok(reader);
            }
            Ok((_, answer))
                if matches!(offer, Offer::Extend)
                    && matches!(
                        code(&answer),
                        Some("projection.unknown" | "projection.extend_not_superset")
                    ) =>
            {
                eprintln!("cmux link project: sending the full mount after {answer}");
                offer = Offer::Full;
            }
            Ok((_, answer)) => bail!("the machine refused the full listing: {answer}"),
            Err(error) => {
                if began.elapsed() >= GIVE_UP_AFTER {
                    return Err(error);
                }
                note_failure(&mut last_error, &error);
                std::thread::sleep(retry_wait(quiet, &mut backoff));
            }
        }
    }
}
