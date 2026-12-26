//! Files the person drops or pastes into a chat that the composer can't attach as a prompt block
//! (a binary, a large text file): the app sends each one (`_acpmux/file_put {sessionId,
//! fileName, data}`), and the daemon that owns the session writes it owner-only on its own machine, under
//! `<ACPMUX_HOME>/uploads/<session id>/<random>/<name>` (its own folder, so two files may share a
//! name), and answers `{path}`. The composer puts the path in the prompt and the agent opens it
//! with its own tools. A chat on an ssh peer gets the file there: the request names the session, so
//! `peer_forward.rs` takes it to the daemon that owns it, and a peer that does not advertise
//! [`FEATURE`] is refused before anything is sent.
//!
//! The old one-shot request automatically uses the resumable upload path. Peer forwards split
//! large requests into bounded frames; new clients stream with the resumable methods below, in
//! chunks of [`CHUNK_BYTES`]. A file sent that way has no size cap (Leo, 2026-10-26: "I ALREADY SAID WE NEED
//! ARBITARRILY LARGE FILES OF ANY TYPE"), only the disk it is written to.
//!
//! A finished file's bytes are stored once by their SHA-256 however often they are uploaded, and
//! the path above is another name of them ([`store`]); each upload keeps a record of its name,
//! source app, time and hash. The store takes a file after its finish has answered, on a worker
//! thread of its own ([`adopt_later`]), so a finish reads none of a large file's bytes.
//!
//! A chat's files go when the chat is deleted (`_acpmux/kill` with purge, [`remove_session`]; not
//! when Bring Back replaces its closed copy under the same id, `transfer_in.rs`), and
//! any file goes once it is older than `uploadsMaxAgeDays` (default 30; 0 keeps them), read from
//! the UUIDv7 name of its folder ([`sweep`], at the daemon's start and every day after), unless
//! its chat is kept (pinned or starred, `_acpmux/uploads_keep`). Stored bytes go once no upload
//! names them. A folder the daemon did not name that way is never deleted.

use crate::rpc::RpcError;
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

/// The `initialize` feature of a daemon that takes `_acpmux/file_put`.
pub const FEATURE: &str = "filePut";

pub(crate) mod store;
pub(crate) mod web;
pub mod window;
/// The resumable upload feature advertised by current daemons.
pub const CHUNKS_FEATURE: &str = "filePutChunks";
/// `_acpmux/file_put_status`, finish `sha256`, `upload.*` reasons and `upload.diskFull`.
pub const RESUME_FEATURE: &str = "uploadResume";
/// Largest one-shot frame sent to an older peer; larger files use chunked uploads.
pub const LEGACY_MAX_BYTES: usize = 10 << 20;
/// The largest decoded chunk. Its base64 form stays below one MiB on the wire.
pub const CHUNK_BYTES: usize = 512 << 10;

pub(crate) use crate::hub_parts::upload_session_dir as session_dir;
use crate::hub_parts::uploads_root as root;

/// Whether `file`, opened at `path` below the resolved folder `dir` and with more than one name,
/// is one of that chat's uploads whose other names are the store's (`store`): `dir` is a chat's
/// own uploads folder (a direct child of the uploads root), and the record of the file's folder
/// names stored bytes that are this very file. A reader that refuses a file with another name
/// (`media_read.rs`) accepts this one; a link anywhere else (a chat's folder, `/tmp`, home), or
/// one whose record names other bytes, stays refused.
#[cfg(unix)]
pub(crate) fn is_stored_upload(dir: &Path, path: &Path, file: &std::fs::File) -> bool {
    let root = root();
    let real = std::fs::canonicalize(&root).unwrap_or_else(|_| root.clone());
    dir.parent() == Some(real.as_path())
        && path.starts_with(dir)
        && store::is_stored_link(&root, path, file)
}

/// No store links off unix: every file with another name stays refused.
#[cfg(not(unix))]
pub(crate) fn is_stored_upload(_: &Path, _: &Path, _: &std::fs::File) -> bool {
    false
}

/// Deletes session `id`'s uploads: the chat was deleted. Under the sweep's lock, which the store
/// takes to put a finished upload in ([`adopt_now`]): one it is taking is either recorded before
/// this reads the hashes, or found gone after. Blocking: run it off the runtime.
pub(crate) fn remove_session(id: &str) {
    let Some(dir) = session_dir(id) else { return };
    let _in_use = IN_USE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    // Read before they go, so only those stored bytes are checked after.
    let hashes = store::hashes_under(&dir);
    // Never follows a symlink: `remove_dir_all` removes the link, not what it names. Through
    // the held home (`home_fs`): a home replaced meanwhile keeps its chat's uploads.
    match crate::home_fs::remove_dir_all(&dir) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => tracing::warn!(session = id, "uploads not deleted: {e}"),
    }
    store::release(&root(), &hashes);
}

/// Marks session `id`'s uploads kept (its chat is pinned or starred) or not: the age sweep passes
/// a kept chat over, so its files stay until the chat is deleted. Blocking.
pub(crate) fn set_kept(id: &str, kept: bool) -> anyhow::Result<()> {
    let dir = session_dir(id).ok_or_else(|| anyhow::anyhow!("no such chat"))?;
    store::set_kept(&dir, kept)
}

/// When the folder `name` was made, in Unix ms: the time a UUIDv7 name holds ([`put`] names each
/// file's folder so); None for any other name.
fn made_at(name: &str) -> Option<u64> {
    let id = uuid::Uuid::try_parse(name).ok().filter(|id| id.get_version_num() == 7)?;
    let (secs, nanos) = id.get_timestamp()?.to_unix();
    Some(secs * 1000 + u64::from(nanos) / 1_000_000)
}

/// Whether `path` is inside this daemon's uploads folder (no `..`).
pub(crate) fn is_upload(path: &Path) -> bool {
    path.starts_with(root())
        && !path.components().any(|c| matches!(c, std::path::Component::ParentDir))
}

/// Held while the sweep decides on and deletes an upload, and while a prompt marks one used and
/// checks it is there ([`touch`]): an upload in use is never deleted between the two.
pub(crate) static IN_USE: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// The marker of an upload folder's last use ([`touch`]).
const USED: &str = ".used";

/// Marks the upload folder of `file` as used now, so the age sweep keeps it for another
/// `uploadsMaxAgeDays` from its last use, not its upload: a prompt that names it, or a turn that
/// starts with it. The caller holds [`IN_USE`] across this and its check that the file is there,
/// and refuses the prompt when the mark cannot be written: the sweep would not know it is in use.
/// Blocking.
pub(crate) fn touch(file: &Path) -> anyhow::Result<()> {
    let dir = file.parent().ok_or_else(|| anyhow::anyhow!("{} has no folder", file.display()))?;
    crate::agent_tools::write_private(&dir.join(USED), &[])
}

/// When upload folder `dir` was last used, in Unix ms; 0 when never: marked used ([`touch`]: a
/// prompt, a turn, a status call), or written to (its `.part`, an unfinished upload's bytes).
fn used_at(dir: &Path) -> u64 {
    let at = |name: &str| {
        let modified = std::fs::symlink_metadata(dir.join(name)).and_then(|m| m.modified());
        modified
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map_or(0, |d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
    };
    at(USED).max(at(".part"))
}

/// Deletes each upload under `root` older than `max_age` at `now_ms`, and a session folder it
/// leaves empty, then the stored bytes no upload names any more; answers how many uploads went.
/// Only real folders with a UUIDv7 name are read as uploads: a symlink, a file or another name is
/// kept, and so is every upload of a kept chat ([`set_kept`]). Blocking: run it off the runtime.
pub(crate) fn sweep(root: &Path, now_ms: u64, max_age: Duration) -> usize {
    let cutoff = now_ms.saturating_sub(u64::try_from(max_age.as_millis()).unwrap_or(u64::MAX));
    let real_dirs =
        |dir: &Path| {
            std::fs::read_dir(dir).into_iter().flatten().flatten().filter(|entry| {
                entry.file_type().is_ok_and(|kind| kind.is_dir() && !kind.is_symlink())
            })
        };
    let mut removed = 0;
    // Not the store (a dot name, never a chat's), and not a kept chat.
    let chats = real_dirs(root).filter(|chat| {
        !chat.file_name().to_string_lossy().starts_with('.') && !store::is_kept(&chat.path())
    });
    for session in chats {
        for upload in real_dirs(&session.path()) {
            // Made and last used before the cutoff (`used_at`), decided and deleted under `IN_USE`
            // and the upload's own lock, so no write, status, finish or cancel on it runs between.
            let _held = IN_USE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let _upload = upload.file_name().to_str().map(hold);
            let old = upload.file_name().to_str().and_then(made_at).is_some_and(|at| at < cutoff)
                && used_at(&upload.path()) < cutoff;
            if old && crate::home_fs::remove_dir_all(upload.path()).is_ok() {
                removed += 1;
            }
        }
        // Only an empty folder goes (`remove_dir` refuses any other).
        let _ = crate::home_fs::remove_dir(session.path());
    }
    store::collect(root);
    removed
}

impl super::Hub {
    /// The age cap's sweep (module docs): at the start, then every day. `uploadsMaxAgeDays` is
    /// read at each sweep, so a config reload applies from the next.
    pub fn start_upload_sweep(self: &Arc<Self>) {
        let hub = self.clone();
        tokio::spawn(async move {
            let mut every = tokio::time::interval(Duration::from_secs(24 * 60 * 60));
            every.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                every.tick().await;
                let Some(max_age) = hub.config.read().await.uploads_max_age() else { continue };
                let now = crate::store::now_ms();
                match tokio::task::spawn_blocking(move || sweep(&root(), now, max_age)).await {
                    Ok(0) => {}
                    Ok(n) => tracing::info!(uploads = n, "deleted uploads past the age cap"),
                    Err(e) => tracing::warn!("the upload sweep failed: {e}"),
                }
            }
        });
    }
}

/// A name a folder holds as one plain file (the app's `AgentPaneUpload.isFileName`): 1 to 255
/// UTF-8 bytes, not a dot file (nor `.` or `..`), no `/`, one plain path component, and no control
/// or bidirectional formatting character. On Windows also no `\` or `:` (a drive prefix such as
/// `C:x` replaces the folder it is joined to) and no device name (`windows_device_name`).
pub fn is_file_name(name: &str) -> bool {
    is_file_name_for(name, cfg!(windows))
}

/// `is_file_name` with Windows' rules when `windows`.
fn is_file_name_for(name: &str, windows: bool) -> bool {
    if !(1..=255).contains(&name.len())
        || name.starts_with('.')
        || name.contains('/')
        || (windows && (name.contains('\\') || name.contains(':') || windows_device_name(name)))
    {
        return false;
    }
    let mut parts = std::path::Path::new(name).components();
    if !matches!((parts.next(), parts.next()), (Some(std::path::Component::Normal(_)), None)) {
        return false;
    }
    !name.chars().any(|c| {
        let v = u32::from(c);
        v < 0x20
            || v == 0x7f
            || (0x80..=0x9f).contains(&v)
            || (0x202a..=0x202e).contains(&v)
            || (0x2066..=0x2069).contains(&v)
            || v == 0x200e
            || v == 0x200f
    })
}

/// A name Windows does not keep as its own file in a folder: a device (`CON`, `PRN`, `AUX`, `NUL`,
/// `COM1`-`COM9`, `LPT1`-`LPT9` and their superscript-digit forms, `CONIN$`, `CONOUT$`) with any
/// extension, in any case, and a name that ends in a dot or a space, which Windows drops.
/// https://learn.microsoft.com/windows/win32/fileio/naming-a-file#naming-conventions
fn windows_device_name(name: &str) -> bool {
    if name.ends_with(['.', ' ']) {
        return true;
    }
    let stem = name.split('.').next().unwrap_or(name).trim_end_matches(' ').to_uppercase();
    if matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$") {
        return true;
    }
    let mut chars = stem.chars();
    let head: String = chars.by_ref().take(3).collect();
    matches!(head.as_str(), "COM" | "LPT")
        && matches!(
            (chars.next(), chars.next()),
            (Some('1'..='9' | '\u{b9}' | '\u{b2}' | '\u{b3}'), None)
        )
}

/// A chunk past the size its upload began with.
fn past_declared(size: u64) -> RpcError {
    RpcError::invalid_params(format!("the upload began as {size} bytes"))
        .with_data(json!({"reason": "filePut.pastSize", "size": size}))
}

fn upload_id(id: &str) -> Option<String> {
    uuid::Uuid::try_parse(id).ok().filter(|id| id.get_version_num() == 7).map(|id| id.to_string())
}

fn part_path(session: &str, upload: &str) -> Option<PathBuf> {
    Some(session_dir(session)?.join(upload_id(upload)?).join(".part"))
}

fn meta_path(session: &str, upload: &str) -> Option<PathBuf> {
    Some(session_dir(session)?.join(upload_id(upload)?).join(".meta"))
}

/// Where a finished upload `upload` of session `session` named `name` is (`finish`); None for an
/// id that is not a UUIDv7 or a name that is not a plain file name (`prompt_uploads.rs`).
pub(crate) fn finished_path(session: &str, upload: &str, name: &str) -> Option<PathBuf> {
    is_file_name(name).then_some(())?;
    Some(session_dir(session)?.join(upload_id(upload)?).join(name))
}

/// Opens a finished upload at `path` ([`finished_path`]) to read: its chat's folder and its own
/// folder are real folders (no symlink anywhere below `uploads`), and the file is this user's
/// owner-only file with no other name (one hard link), so nothing outside the uploads can be
/// read through it. `NotFound` when it is not there. Blocking.
pub(crate) fn open_finished(path: &Path) -> std::io::Result<std::fs::File> {
    for dir in path.ancestors().skip(1).take(2) {
        let meta = std::fs::symlink_metadata(dir)?;
        if !meta.is_dir() {
            return Err(std::io::Error::other(format!("{} is not a folder", dir.display())));
        }
    }
    let file = crate::config::private_state_file(path).map_err(|e| {
        match e.chain().find_map(|c| c.downcast_ref::<std::io::Error>()) {
            Some(io) if io.kind() == std::io::ErrorKind::NotFound => {
                std::io::Error::from(std::io::ErrorKind::NotFound)
            }
            _ => std::io::Error::other(e.to_string()),
        }
    })?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        // Its one other name may be the store's own (`store`), and nothing else's.
        if file.metadata()?.nlink() != 1 && !store::is_stored_link(&root(), path, &file) {
            return Err(std::io::Error::other(format!("{} has another name", path.display())));
        }
    }
    Ok(file)
}

fn begin(session: &str, params: &Value) -> Result<Value, RpcError> {
    let name = params
        .get("fileName")
        .and_then(Value::as_str)
        .filter(|name| is_file_name(name))
        .ok_or_else(|| {
            RpcError::invalid_params("fileName must be a plain file name")
                .with_data(json!({"reason": "filePut.name"}))
        })?;
    let size = params
        .get("size")
        .and_then(Value::as_u64)
        .ok_or_else(|| RpcError::invalid_params("size is required"))?;
    let id = uuid::Uuid::now_v7().to_string();
    let path = part_path(session, &id).ok_or_else(|| RpcError::invalid_params("no such chat"))?;
    let parent = path.parent().ok_or_else(|| RpcError::internal("upload path has no parent"))?;
    crate::config::private_state_dir(parent)
        .map_err(|e| failed_anyhow("cannot start upload", parent, &e, None))?;
    // The one failure about size: the disk that would hold it has no room (Leo, 2026-10-26).
    if let Some(free) = free_bytes(parent)
        && free < size
    {
        let _ = crate::home_fs::remove_dir(parent);
        return Err(disk_full(parent, Some(size), Some(free), None));
    }
    crate::agent_tools::write_private(&path, &[])
        .map_err(|e| failed_anyhow("cannot start upload", &path, &e, None))?;
    let meta =
        meta_path(session, &id).ok_or_else(|| RpcError::invalid_params("invalid uploadId"))?;
    // The app the file came from, when the sender says: kept in the upload's record (`store`).
    let source = params
        .get("source")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control));
    let metadata =
        serde_json::to_vec(&json!({"fileName": name, "size": size, "source": source}))
            .map_err(|e| RpcError::internal(format!("cannot encode upload metadata: {e}")))?;
    crate::agent_tools::write_private(&meta, &metadata)
        .map_err(|e| failed_anyhow("cannot record upload", &meta, &e, None))?;
    let mut answer = json!({"uploadId": id, "fileName": name, "size": size});
    // An upload for one prompt alone (`attach::blocks_for`): a token only its sender learns, which
    // the prompt's reference carries to have it deleted if the prompt is refused
    // (`prompt_uploads::owned`). A reference without it deletes nothing.
    if params.get("forPrompt") == Some(&Value::Bool(true)) {
        let mut bytes = [0u8; 16];
        getrandom::fill(&mut bytes)
            .map_err(|e| RpcError::internal(format!("the OS random generator: {e}")))?;
        let token: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
        let owner = parent.join(OWNER);
        crate::agent_tools::write_private(&owner, token.as_bytes())
            .map_err(|e| failed_anyhow("cannot record upload", &owner, &e, None))?;
        answer.set("ownerToken", json!(token));
    }
    Ok(answer)
}

/// The file in an upload's folder that holds its owner token ([`begin`] with `forPrompt`).
const OWNER: &str = ".owner";

/// The folder of upload `upload` of session `session` when `token` is its owner token: the
/// sender that began it for one prompt alone. Blocking.
pub(crate) fn owned_dir(session: &str, upload: &str, token: &str) -> Option<PathBuf> {
    let dir = upload_dir(session, upload)?;
    let saved = std::fs::read(dir.join(OWNER)).ok()?;
    (!token.is_empty() && saved == token.as_bytes()).then_some(dir)
}

fn chunk(params: &Value) -> Result<Value, RpcError> {
    let (session, upload, offset, bytes) = chunk_parts(params)?;
    append(&session, &upload, offset, &bytes)
}

/// A chunk's session, upload, offset and decoded bytes.
fn chunk_parts(params: &Value) -> Result<(String, String, u64, Vec<u8>), RpcError> {
    let upload = params
        .get("uploadId")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("uploadId is required"))?;
    let session = params
        .get("sessionId")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("sessionId is required"))?;
    let offset = params
        .get("offset")
        .and_then(Value::as_u64)
        .ok_or_else(|| RpcError::invalid_params("offset is required"))?;
    let data = params
        .get("data")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("data (base64) is required"))?;
    if decoded_len(data) > CHUNK_BYTES {
        return Err(RpcError::invalid_params(format!(
            "a chunk is at most {} KiB",
            CHUNK_BYTES >> 10
        )));
    }
    use base64::Engine;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(data)
        .map_err(|e| RpcError::invalid_params(format!("data is not base64: {e}")))?;
    Ok((session.to_owned(), upload.to_owned(), offset, bytes))
}

/// `_acpmux/file_put_chunk` of a sender that may keep a window of chunks in flight
/// (`window.rs`): a chunk that came ahead of the bytes before it waits its turn. Its bytes are
/// decoded once, whatever the waits.
pub(crate) async fn chunk_in_turn(params: Value) -> Result<Value, RpcError> {
    let (session, upload, offset, bytes) =
        tokio::task::spawn_blocking(move || chunk_parts(&params))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))??;
    let bytes = Arc::new(bytes);
    let id = upload.clone();
    window::in_turn(&id, offset, move || append(&session, &upload, offset, &bytes)).await
}

/// `_acpmux/file_put_finish` of chat `session`: one marked [`window::IN_FLIGHT`] waits for the
/// bytes its sender's chunks still carry.
pub(crate) async fn finish_in_turn(session: String, params: Value) -> Result<Value, RpcError> {
    let waits = params.get(window::IN_FLIGHT) == Some(&Value::Bool(true));
    let upload = params.get("uploadId").and_then(Value::as_str).map(str::to_owned);
    let size = params.get("size").and_then(Value::as_u64);
    let (Some(upload), Some(size), true) = (upload, size, waits) else {
        return tokio::task::spawn_blocking(move || finish(&session, &params))
            .await
            .map_err(|e| RpcError::internal(e.to_string()))?;
    };
    let params = Arc::new(params);
    window::in_turn(&upload, size, move || finish(&session, &params)).await
}

/// No unfinished upload `upload` of this chat.
fn unknown(upload: &str) -> RpcError {
    RpcError::invalid_params(format!("unknown upload {upload}"))
        .with_data(json!({"reason": "upload.unknown"}))
}

/// One upload's calls (append, status, finish, cancel) run one at a time: a write and its
/// cut-back, a finish's check and rename, never interleave with another call on the same upload.
/// Striped by upload id, so the set is fixed and needs no cleanup.
fn hold(upload: &str) -> std::sync::MutexGuard<'static, ()> {
    static LOCKS: [std::sync::Mutex<()>; STRIPES] = [const { std::sync::Mutex::new(()) }; STRIPES];
    let [first, ..] = &LOCKS;
    LOCKS
        .get(stripe(upload))
        .unwrap_or(first)
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// The stripes of [`hold`] and of an upload's turn (`window.rs`).
const STRIPES: usize = 64;

/// Upload `upload`'s stripe: by the id as its folder is named (`upload_id`), so every spelling of
/// one id shares it.
fn stripe(upload: &str) -> usize {
    let canonical = upload_id(upload).unwrap_or_else(|| upload.to_owned());
    canonical.bytes().fold(0usize, |h, b| h.wrapping_mul(31).wrapping_add(usize::from(b))) % STRIPES
}

/// The declared `{fileName, size}` of unfinished upload `upload`.
fn declared(session: &str, upload: &str) -> Result<(String, u64), RpcError> {
    let meta = meta_path(session, upload).ok_or_else(|| unknown(upload))?;
    let file = crate::config::private_state_file(&meta).map_err(|_| unknown(upload))?;
    let declared: Value = serde_json::from_reader(std::io::BufReader::new(file))
        .map_err(|e| RpcError::invalid_params(format!("invalid upload metadata: {e}")))?;
    let name = declared.get("fileName").and_then(Value::as_str).map(str::to_owned);
    let size = declared.get("size").and_then(Value::as_u64);
    name.zip(size).ok_or_else(|| RpcError::invalid_params("invalid upload metadata"))
}

/// Appends `bytes` at `offset`, which must be the upload's current end, and answers the new end
/// once the bytes are on disk: a base64 chunk's and a binary data frame's write
/// (`server/upload_frames.rs`). Blocking: run it off the runtime.
pub(crate) fn append(
    session: &str,
    upload: &str,
    offset: u64,
    bytes: &[u8],
) -> Result<Value, RpcError> {
    let _held = hold(upload);
    let (_, size) = declared(session, upload)?;
    let path = part_path(session, upload).ok_or_else(|| unknown(upload))?;
    let mut file = crate::config::private_state_rw(&path).map_err(|_| unknown(upload))?;
    let current = file.metadata().map_err(|e| RpcError::internal(e.to_string()))?.len();
    if current != offset {
        return Err(RpcError::invalid_params(format!("upload offset is {current}, got {offset}"))
            .with_data(json!({"reason": "upload.offset", "offset": current})));
    }
    let next = current.saturating_add(bytes.len() as u64);
    if next > size {
        return Err(past_declared(size));
    }
    let write = |file: &mut std::fs::File| -> std::io::Result<()> {
        file.seek(SeekFrom::End(0))?;
        file.write_all(bytes)?;
        file.sync_data()
    };
    if let Err(e) = write(&mut file) {
        // A short write leaves the file past `current`: cut it back, so the sender resumes there.
        let _ = file.set_len(current);
        return Err(failed("cannot append upload", &path, &e, Some(current)));
    }
    drop(_held);
    // A chunk behind this one waiting its turn (`window::in_turn`) looks again.
    window::bump(upload);
    Ok(json!({"offset": next}))
}

/// `_acpmux/file_put_status`: where an upload stands, so a sender resumes after a disconnect or
/// a restart. `{uploadId, fileName, size, offset, finished, path?}`. Blocking.
fn status(session: &str, params: &Value) -> Result<Value, RpcError> {
    let upload = params
        .get("uploadId")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("uploadId is required"))?;
    // A sender asking where an upload stands is using it, finished or not: marked used under
    // the sweep's lock (`IN_USE`, then the upload's, the order the sweep takes them), so the
    // sweep never deletes one it just answered for.
    let _in_use = IN_USE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let _held = hold(upload);
    let dir = part_path(session, upload)
        .and_then(|p| p.parent().map(Path::to_path_buf))
        .ok_or_else(|| unknown(upload))?;
    let mark = |file: &Path| {
        touch(file).map_err(|e| {
            RpcError::internal(format!("cannot mark upload {upload} in use: {e}"))
                .with_data(json!({"reason": "upload.unreadable"}))
        })
    };
    // Unfinished: its `.part`. A finish that renamed it and stopped before removing `.meta`
    // (a crash) left the finished file, which the scan below finds.
    if let Ok((name, size)) = declared(session, upload)
        && let Ok(part) = std::fs::symlink_metadata(dir.join(".part"))
    {
        mark(&dir.join(".part"))?;
        return Ok(json!({"uploadId": upload, "fileName": name, "size": size,
            "offset": part.len(), "finished": false}));
    }
    // A finished upload's folder holds its one file (`finish`).
    for entry in std::fs::read_dir(&dir).map_err(|_| unknown(upload))?.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let meta = std::fs::symlink_metadata(entry.path());
        if let Ok(meta) = meta
            && meta.is_file()
            && is_file_name(&name)
        {
            mark(&entry.path())?;
            return Ok(json!({"uploadId": upload, "fileName": name, "size": meta.len(),
                "offset": meta.len(), "finished": true,
                "path": entry.path().to_string_lossy()}));
        }
    }
    Err(unknown(upload))
}

use store::sha256_of;

/// Whether `e` says the disk (or the owner's quota) is full.
pub(crate) fn is_disk_full(e: &std::io::Error) -> bool {
    #[cfg(unix)]
    let full = [libc::ENOSPC, libc::EDQUOT];
    // ERROR_HANDLE_DISK_FULL, ERROR_DISK_FULL.
    #[cfg(windows)]
    let full = [39, 112];
    #[cfg(not(any(unix, windows)))]
    let full: [i32; 0] = [];
    e.raw_os_error().is_some_and(|code| full.contains(&code))
}

/// `upload.diskFull`: the one size failure, naming this host and the path that had no room.
pub(crate) fn disk_full(
    path: &Path,
    needed: Option<u64>,
    free: Option<u64>,
    offset: Option<u64>,
) -> RpcError {
    let host = crate::host_pressure::host_name();
    RpcError::new(-32000, format!("the disk on {host} is full at {}", path.display())).with_data(
        json!({"reason": "upload.diskFull", "host": host, "path": path.to_string_lossy(),
            "needed": needed, "free": free, "offset": offset, "retryable": false}),
    )
}

/// An I/O failure writing `path`: `upload.diskFull` when the disk is full.
fn failed(what: &str, path: &Path, e: &std::io::Error, offset: Option<u64>) -> RpcError {
    if is_disk_full(e) {
        disk_full(path, None, None, offset)
    } else {
        RpcError::internal(format!("{what}: {e}"))
    }
}

fn failed_anyhow(what: &str, path: &Path, e: &anyhow::Error, offset: Option<u64>) -> RpcError {
    match e.chain().find_map(|cause| cause.downcast_ref::<std::io::Error>()) {
        Some(io) => failed(what, path, io, offset),
        None => RpcError::internal(format!("{what}: {e}")),
    }
}

/// Bytes free to this user on the file system of `dir`; None where unknown.
#[cfg(unix)]
fn free_bytes(dir: &Path) -> Option<u64> {
    use std::os::unix::ffi::OsStrExt;
    let c = std::ffi::CString::new(dir.as_os_str().as_bytes()).ok()?;
    // SAFETY: a NUL-terminated path and a zeroed struct statvfs fills.
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: as above.
    let rc = unsafe { libc::statvfs(c.as_ptr(), &mut st) };
    #[allow(clippy::useless_conversion)]
    (rc == 0).then(|| u64::from(st.f_bavail).saturating_mul(u64::from(st.f_frsize)))
}

#[cfg(not(unix))]
fn free_bytes(_dir: &Path) -> Option<u64> {
    None
}

/// `_acpmux/file_put_finish`: the upload's bytes get its name, read-only, and the answer is
/// `{path, size, uploadId}` with nothing read on the way unless the sender gave a `sha256` to
/// check. The store takes the file after ([`adopt_later`]). Blocking.
fn finish(session: &str, params: &Value) -> Result<Value, RpcError> {
    let later = std::cell::Cell::new(None);
    let answer = finish_held(session, params, &later);
    // Handed off once the upload's lock is let go: the store takes the sweep's lock, then it.
    if let Some(job) = later.take() {
        adopt_later(job);
    }
    answer
}

/// [`finish`] under the upload's own lock; `later` gets the file the store is to take.
fn finish_held(
    session: &str,
    params: &Value,
    later: &std::cell::Cell<Option<Adopt>>,
) -> Result<Value, RpcError> {
    let upload = params
        .get("uploadId")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("uploadId is required"))?;
    let name = params
        .get("fileName")
        .and_then(Value::as_str)
        .filter(|name| is_file_name(name))
        .ok_or_else(|| RpcError::invalid_params("fileName must be a plain file name"))?;
    let size = params
        .get("size")
        .and_then(Value::as_u64)
        .ok_or_else(|| RpcError::invalid_params("size is required"))?;
    let want = match params.get("sha256") {
        None | Some(Value::Null) => None,
        Some(Value::String(h))
            if h.len() == 64 && h.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')) =>
        {
            Some(h.as_str())
        }
        Some(_) => return Err(RpcError::invalid_params("sha256 is 64 lowercase hex digits")),
    };
    let _held = hold(upload);
    let part = part_path(session, upload).ok_or_else(|| unknown(upload))?;
    let meta = meta_path(session, upload).ok_or_else(|| unknown(upload))?;
    let dir = part.parent().ok_or_else(|| RpcError::internal("upload has no folder"))?;
    let path = dir.join(name);
    let done = || std::fs::symlink_metadata(&path).is_ok_and(|m| m.is_file() && m.len() == size);
    // Finished already: a finish whose answer was lost is answered again, its `sha256` checked
    // against the file's bytes.
    let again = || -> Result<Value, RpcError> {
        if let Some(want) = want {
            let got =
                sha256_of(&path).map_err(|e| failed("cannot read upload", &path, &e, None))?;
            if got != want {
                return Err(RpcError::invalid_params("the upload's sha256 does not match")
                    .with_data(json!({"reason": "upload.corrupt", "sha256": got})));
            }
        }
        // One the store never took (the daemon stopped first) is handed to it now.
        if store::record(dir).is_none() {
            let (sha256, source) = (want.map(str::to_owned), source_of(&meta));
            let at = crate::store::now_ms();
            later.set(Some(Adopt { file: path.clone(), sha256, source, at }));
        }
        Ok(finished(&path, size, upload))
    };
    let declared = match declared(session, upload) {
        Ok(declared) => declared,
        Err(e) => return if done() { again() } else { Err(e) },
    };
    if declared.0 != name || declared.1 != size {
        return Err(RpcError::invalid_params("upload metadata does not match"));
    }
    let current = match std::fs::metadata(&part) {
        Ok(m) => m.len(),
        // Renamed by a finish that stopped before removing `.meta` (a crash): finished.
        Err(_) if done() => {
            let answer = again()?;
            let _ = crate::home_fs::remove_file(&meta);
            return Ok(answer);
        }
        Err(_) => return Err(unknown(upload)),
    };
    if current != size {
        return Err(RpcError::invalid_params(format!(
            "upload has {current} bytes, expected {size}"
        ))
        .with_data(json!({"reason": "upload.incomplete", "offset": current})));
    }
    let mut hash = None;
    if let Some(want) = want {
        let got = sha256_of(&part).map_err(|e| failed("cannot read upload", &part, &e, None))?;
        if got != want {
            // The bytes are not the sender's: it begins again.
            let _ = crate::home_fs::remove_file(&part);
            let _ = crate::home_fs::remove_file(&meta);
            return Err(RpcError::invalid_params("the upload's sha256 does not match")
                .with_data(json!({"reason": "upload.corrupt", "sha256": got})));
        }
        hash = Some(got);
    }
    let source = source_of(&meta);
    // Through the held home (`home_fs`): a home replaced after this check never gets the
    // finished file, nor loses an upload of its own (#41372 review F3).
    crate::config::refuse_lost_home(&path)
        .map_err(|e| failed_anyhow("cannot finish upload", &path, &e, None))?;
    crate::home_fs::rename(&part, &path)
        .map_err(|e| failed("cannot finish upload", &path, &e, None))?;
    let _ = crate::home_fs::remove_file(&meta);
    // Read-only from its answer on, as it is once stored (`store`), so the bytes the store hashes
    // after are the ones that were sent.
    #[cfg(unix)]
    if let Err(e) = crate::home_fs::set_mode(&path, 0o400) {
        tracing::warn!("upload {upload} not made read-only: {e}");
    }
    // Stored once by its bytes (`store`), after this answers: the file is finished at its path
    // either way, and one that cannot be stored keeps its own copy there.
    let at = crate::store::now_ms();
    later.set(Some(Adopt { file: path.clone(), sha256: hash, source, at }));
    drop(_held);
    window::bump(upload);
    Ok(finished(&path, size, upload))
}

/// The app an unfinished upload came from, from its `.meta` (`begin`), when its sender said.
fn source_of(meta: &Path) -> Option<String> {
    let bytes = std::fs::read(meta).ok()?;
    let meta = serde_json::from_slice::<Value>(&bytes).ok()?;
    meta.get("source").and_then(Value::as_str).map(str::to_owned)
}

/// A finished upload the store has yet to take ([`adopt_later`]).
struct Adopt {
    /// The finished file, `<uploads>/<chat>/<upload id>/<name>`.
    file: PathBuf,
    /// Its SHA-256 when the finish already checked the sender's; otherwise the store hashes it.
    sha256: Option<String>,
    /// The app it came from, when its sender said.
    source: Option<String>,
    /// When it finished, Unix ms.
    at: u64,
}

/// How many finished uploads may wait for the store at once. One worker thread takes them in
/// turn, so no more than this many wait and one file is hashed at a time; a finish past it
/// leaves its upload its own copy with no record, as a store that failed does, and warns.
const ADOPT_QUEUE: usize = 256;

#[cfg(test)]
thread_local! {
    /// Whether this thread's finishes store their upload before they answer: a lost-home race
    /// test holds the store's checks on its own thread (`lost_home_race_tests::forced`).
    static ADOPT_INLINE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Hands finished upload `job` to the store's one worker thread ([`adopt_now`]), so a finish
/// answers without reading the file (Leo, 2026-11-17: dropping a large file into a chat should
/// never make the person wait). Never blocks: a full queue is warned of and dropped
/// ([`ADOPT_QUEUE`]).
fn adopt_later(job: Adopt) {
    use std::sync::mpsc::{SyncSender, TrySendError};
    #[cfg(test)]
    if ADOPT_INLINE.with(std::cell::Cell::get) {
        return adopt_now(&job);
    }
    static QUEUE: std::sync::OnceLock<Option<SyncSender<Adopt>>> = std::sync::OnceLock::new();
    let queue = QUEUE.get_or_init(|| {
        let (send, jobs) = std::sync::mpsc::sync_channel::<Adopt>(ADOPT_QUEUE);
        let worker = std::thread::Builder::new()
            .name("acpmux-upload-store".into())
            .spawn(move || jobs.into_iter().for_each(|job| adopt_now(&job)));
        match worker {
            Ok(_) => Some(send),
            Err(e) => {
                tracing::warn!("no upload store worker: {e}");
                None
            }
        }
    });
    let job = match queue.as_ref().map(|send| send.try_send(job)) {
        Some(Ok(())) => return,
        Some(Err(TrySendError::Full(job) | TrySendError::Disconnected(job))) => job,
        None => return tracing::warn!("upload kept as its own copy: no store worker"),
    };
    tracing::warn!("upload {} kept as its own copy: the store is behind", job.file.display());
}

/// What says a finished file is still the one that finished: its file id, size and last write.
fn stamp(file: &Path) -> Option<(u64, u64, u64, Option<std::time::SystemTime>)> {
    let meta = std::fs::symlink_metadata(file).ok().filter(std::fs::Metadata::is_file)?;
    #[cfg(unix)]
    let id = {
        use std::os::unix::fs::MetadataExt;
        (meta.dev(), meta.ino())
    };
    #[cfg(not(unix))]
    let id = (0, 0);
    Some((id.0, id.1, meta.len(), meta.modified().ok()))
}

/// Puts finished upload `job` into the store ([`store::adopt`]) unless it is gone, changed or
/// stored already. The file is hashed with no lock held; it is linked and its record written
/// under the sweep's lock and the upload's own, which every deleter of an upload takes
/// (`remove_session`, `remove_uploads`, `cancel`, `sweep`), so a chat deleted meanwhile is never
/// brought back by its record and leaves no stored bytes that nothing names. A failure leaves
/// the file its own copy at its path and warns. Blocking.
fn adopt_now(job: &Adopt) {
    let Some(dir) = job.file.parent() else { return };
    let Some(upload) = dir.file_name().and_then(|n| n.to_str()) else { return };
    let Some(before) = stamp(&job.file) else { return };
    if store::record(dir).is_some() {
        return;
    }
    let hash = match &job.sha256 {
        Some(hash) => hash.clone(),
        None => match sha256_of(&job.file) {
            Ok(hash) => hash,
            Err(e) => return tracing::warn!("upload {upload} kept as its own copy: {e}"),
        },
    };
    let _in_use = IN_USE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let _held = hold(upload);
    // Deleted, or written to, while it was hashed: nothing to store, or not these bytes.
    if stamp(&job.file) != Some(before) || store::record(dir).is_some() {
        return tracing::debug!("upload {upload} changed before the store took it");
    }
    let (source, at) = (job.source.as_deref(), job.at);
    if let Err(e) = store::adopt(&root(), &job.file, Some(&hash), source, at) {
        tracing::warn!("upload {upload} kept as its own copy: {e}");
    }
}

/// A finish's answer: the finished file's path and byte count, and the upload it was, all a
/// sender needs to call it finished (`docs/prompt-uploads.md` section 1b).
fn finished(path: &Path, size: u64, upload: &str) -> Value {
    let id = upload_id(upload).unwrap_or_else(|| upload.to_owned());
    json!({"path": path.to_string_lossy(), "size": size, "uploadId": id})
}

/// The request's `fileName` and `data` (base64) when they keep the contract, before anything is
/// decoded or sent on: large peer forwards are split into resumable chunks. (Not `name`: that
/// names a session (`server::session_key`), and a forward to a peer drops it.)
pub fn check(params: &Value) -> Result<(&str, &str), RpcError> {
    let name = params
        .get("fileName")
        .and_then(Value::as_str)
        .filter(|name| is_file_name(name))
        .ok_or_else(|| {
            RpcError::invalid_params("fileName must be a plain file name")
                .with_data(json!({"reason": "filePut.name"}))
        })?;
    let data = params
        .get("data")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("data (base64) is required"))?;
    Ok((name, data))
}

/// Validates a resumable chunk before a peer forward sends its base64 frame over the link.
pub fn check_chunk(params: &Value) -> Result<(), RpcError> {
    let data = params
        .get("data")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::invalid_params("data (base64) is required"))?;
    if decoded_len(data) > CHUNK_BYTES {
        return Err(RpcError::invalid_params(format!(
            "a chunk is at most {} KiB",
            CHUNK_BYTES >> 10
        )));
    }
    Ok(())
}

/// The bytes padded base64 `data` decodes to, read from its length and padding with no decode,
/// without materializing a second copy of the file.
pub(crate) fn decoded_len(data: &str) -> usize {
    let pad = data.bytes().rev().take(2).take_while(|&b| b == b'=').count();
    (data.len() / 4 * 3).saturating_sub(pad)
}

/// `_acpmux/file_put` for one of this daemon's chats: an unknown or purged one is refused.
pub async fn handle(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    let id = session.id.clone();
    let answer = tokio::task::spawn_blocking(move || put(&id, &params))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))??;
    reject_purged(&session).await?;
    Ok(answer)
}

pub async fn handle_begin(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    let id = session.id.clone();
    let answer = tokio::task::spawn_blocking(move || begin(&id, &params))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
    reject_purged(&session).await?;
    answer
}

pub async fn handle_chunk(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    if params.get("sessionId").and_then(Value::as_str) != Some(session.id.as_str()) {
        return Err(RpcError::invalid_params("sessionId is required"));
    }
    let answer = chunk_in_turn(params).await;
    reject_purged(&session).await?;
    answer
}

pub async fn handle_finish(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    let answer = finish_in_turn(session.id.clone(), params).await;
    reject_purged(&session).await?;
    answer
}

pub async fn handle_cancel(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    let id = session.id.clone();
    let answer = tokio::task::spawn_blocking(move || cancel(&id, &params))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
    reject_purged(&session).await?;
    answer
}

pub async fn handle_status(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    let id = session.id.clone();
    let answer = tokio::task::spawn_blocking(move || status(&id, &params))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
    reject_purged(&session).await?;
    answer
}

/// `_acpmux/uploads_keep {sessionId, keep}` for one of this daemon's chats: its uploads stay past
/// the age cap while `keep` (the chat is pinned or starred), and age out again once not.
pub async fn handle_keep(hub: &super::Hub, params: Value) -> Result<Value, RpcError> {
    let session = hub.resolve(crate::server::session_key(&params)?)?;
    let keep = params
        .get("keep")
        .and_then(Value::as_bool)
        .ok_or_else(|| RpcError::invalid_params("keep (a boolean) is required"))?;
    let id = session.id.clone();
    tokio::task::spawn_blocking(move || set_kept(&id, keep))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?
        .map_err(|e| RpcError::internal(format!("cannot mark the chat's uploads kept: {e}")))?;
    reject_purged(&session).await?;
    Ok(json!({"sessionId": session.id, "keep": keep}))
}

/// One binary data frame's bytes for this daemon's chat `session` (`server/upload_frames.rs`).
pub async fn handle_data(
    session: Arc<super::Session>,
    upload: String,
    offset: u64,
    bytes: impl AsRef<[u8]> + Send + 'static,
) -> Result<Value, RpcError> {
    let id = session.id.clone();
    let answer = tokio::task::spawn_blocking(move || append(&id, &upload, offset, bytes.as_ref()))
        .await
        .map_err(|e| RpcError::internal(e.to_string()))?;
    reject_purged(&session).await?;
    answer
}

/// A purge can race any blocking upload operation. Remove files created after the purge and
/// reject the late event, while keeping uploads for a chat that was brought back in place.
async fn reject_purged(session: &std::sync::Arc<super::Session>) -> Result<(), RpcError> {
    use std::sync::atomic::Ordering::SeqCst;
    if !session.purged.load(SeqCst) || session.replaced.load(SeqCst) {
        return Ok(());
    }
    let id = session.id.clone();
    let _ = tokio::task::spawn_blocking(move || remove_session(&id)).await;
    Err(RpcError::invalid_params("no such chat"))
}

/// Removes an unfinished resumable upload. The operation is idempotent so a failed client can
/// retry cleanup without learning whether the daemon already removed its partial files.
pub fn cancel(id: &str, params: &Value) -> Result<Value, RpcError> {
    let upload = params
        .get("uploadId")
        .and_then(Value::as_str)
        .and_then(upload_id)
        .ok_or_else(|| RpcError::invalid_params("uploadId is required"))?;
    let token = params.get("ownerToken").and_then(Value::as_str).unwrap_or_default();
    // Under the sweep's lock, so a prompt reading it at that moment never sees it half gone.
    let _in_use = IN_USE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let _held = hold(&upload);
    let Some(dir) = upload_dir(id, &upload) else { return Ok(json!({})) };
    // An upload begun for a prompt goes whole, finished or not, only with its owner token (a
    // sender that will not send the prompt naming it): nobody else's cancel deletes it. Any
    // other upload's cancel deletes it while it is unfinished, as before.
    let owner = dir.join(OWNER);
    let goes = if owner.exists() {
        owned_dir(id, &upload, token).is_some()
    } else {
        dir.join(".part").exists()
    };
    if goes {
        let hashes = store::hashes_under(&dir);
        let _ = crate::home_fs::remove_dir_all(&dir);
        store::release(&root(), &hashes);
    }
    drop(_held);
    // A chunk or a finish waiting its turn hears the upload is gone.
    window::bump(&upload);
    Ok(json!({}))
}

/// Deletes upload folders `dirs` (each an [`upload_dir`]) under the sweep's lock and then each
/// upload's own, the order the sweep and `cancel` take them, so a prompt reading one at that
/// moment never sees it half gone and no write, status, finish or cancel on it runs between.
/// Blocking.
pub(crate) fn remove_uploads(dirs: &[PathBuf]) {
    let _in_use = IN_USE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let mut hashes = Vec::new();
    for dir in dirs {
        let _held = dir.file_name().and_then(|n| n.to_str()).map(hold);
        hashes.extend(store::hashes_under(dir));
        let _ = crate::home_fs::remove_dir_all(dir);
    }
    store::release(&root(), &hashes);
}

/// The folder of upload `upload` of session `session`; None for an id that is not a UUIDv7.
pub(crate) fn upload_dir(session: &str, upload: &str) -> Option<PathBuf> {
    Some(session_dir(session)?.join(upload_id(upload)?))
}

/// Writes the file of `params` for session `id` (this daemon's own) and answers `{path}`.
/// Blocking: run it off the runtime.
pub fn put(id: &str, params: &Value) -> Result<Value, RpcError> {
    let (name, data) = check(params)?;
    let size = decoded_len(data) as u64;
    let began = begin(id, &json!({"fileName": name, "size": size}))?;
    let upload = began
        .get("uploadId")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::internal("upload begin returned no id"))?;
    let metadata = json!({"uploadId": upload, "fileName": name, "size": size});
    let result = (|| {
        let mut reader = base64::read::DecoderReader::new(
            data.as_bytes(),
            &base64::engine::general_purpose::STANDARD,
        );
        let mut buffer = vec![0; CHUNK_BYTES];
        let mut offset = 0;
        loop {
            let bytes = legacy_chunk(&mut reader, size - offset, &mut buffer)?;
            if bytes.is_empty() {
                break;
            }
            append(id, upload, offset, bytes)?;
            offset += bytes.len() as u64;
        }
        finish(id, &metadata)
    })();
    if result.is_err() {
        let _ = cancel(id, &metadata);
    }
    result
}

/// Decode only one bounded chunk, checking the tail too (including malformed empty inputs).
fn legacy_chunk<'a>(
    reader: &mut impl Read,
    remaining: u64,
    buffer: &'a mut [u8],
) -> Result<&'a [u8], RpcError> {
    let n = remaining.min(buffer.len() as u64) as usize;
    let bytes =
        buffer.get_mut(..n).ok_or_else(|| RpcError::internal("invalid upload chunk length"))?;
    let invalid = |e: std::io::Error| RpcError::invalid_params(format!("data is not base64: {e}"));
    if n == 0 {
        let mut tail = [0];
        if reader.read(&mut tail).map_err(invalid)? != 0 {
            return Err(RpcError::invalid_params("data is not padded base64"));
        }
    } else {
        reader.read_exact(bytes).map_err(invalid)?;
    }
    Ok(bytes)
}

/// Adapt a legacy request to the peer's resumable upload API. Only one decoded chunk and
/// its wire encoding are held at a time, besides the caller's already-received legacy string.
/// `header` has the resolved session and the forwarder's trusted provenance, without `data`.
pub(crate) async fn forward_put(
    peer: &crate::peer::Peer,
    header: Value,
    params: &Value,
) -> Result<Value, RpcError> {
    use crate::rpc::method;
    use base64::Engine as _;
    if !peer.supports_file_put_chunks() {
        return Err(peer_unsupported(peer));
    }
    let (name, data) = check(params)?;
    let size = decoded_len(data) as u64;
    let mut request = header;
    request.set("fileName", json!(name));
    request.set("size", json!(size));
    let began = peer.request(method::MUX_FILE_PUT_BEGIN, request.clone()).await?;
    let upload = began
        .get("uploadId")
        .and_then(Value::as_str)
        .ok_or_else(|| RpcError::internal("peer upload begin returned no id"))?;
    request.set("uploadId", json!(upload));
    // A window of chunks in flight and the finish behind them, to a peer that takes them
    // (`window.rs`); one at a time otherwise.
    let mut reader = base64::read::DecoderReader::new(
        data.as_bytes(),
        &base64::engine::general_purpose::STANDARD,
    );
    let mut buffer = vec![0; CHUNK_BYTES];
    let mut offset = 0;
    let next = || -> Result<Option<window::Piece>, RpcError> {
        let bytes = legacy_chunk(&mut reader, size - offset, &mut buffer)?;
        if bytes.is_empty() {
            return Ok(None);
        }
        let piece = window::Piece {
            offset,
            len: bytes.len(),
            data: base64::engine::general_purpose::STANDARD.encode(bytes),
        };
        offset += bytes.len() as u64;
        Ok(Some(piece))
    };
    let send = |m: &'static str, p: Value| peer.request(m, p);
    let result = window::send(send, &request, window::for_peer(peer), next, Some(request.clone()))
        .await
        .and_then(|answer| answer.ok_or_else(|| RpcError::internal("the upload had no finish")));
    if result.is_err() {
        let _ = peer.request(method::MUX_FILE_PUT_CANCEL, request).await;
    }
    result
}

/// Refuses upload or file read `m` between this computer and another one while an administrator
/// forces `DisableFileTransfer`. Only what starts one is refused: a started upload may still be
/// cancelled, and a file that is open is read to its end.
pub(crate) fn check_transfer_allowed(m: &str) -> Result<(), RpcError> {
    let starts = matches!(
        m,
        crate::rpc::method::MUX_FILE_PUT
            | crate::rpc::method::MUX_FILE_PUT_BEGIN
            | crate::rpc::method::MUX_FILE_PUT_CHUNK
            | crate::rpc::method::MUX_FILE_PUT_DATA
            | crate::rpc::method::MUX_MEDIA_OPEN
    );
    if !starts || !cmux_config::managed::locked("DisableFileTransfer") {
        return Ok(());
    }
    Err(RpcError::invalid_params("file transfer is turned off by your organization")
        .with_data(json!({"reason": "policy.fileTransfer"})))
}

/// The refusal for a peer that does not take `_acpmux/file_put`: the app answers that the chat
/// takes no uploads.
pub fn peer_unsupported(peer: &crate::peer::Peer) -> RpcError {
    RpcError::method_not_found(&format!(
        "{} (peer {} runs acpmux build {}; run `acpmux machine update {}`)",
        crate::rpc::method::MUX_FILE_PUT,
        peer.name,
        peer.remote_build().unwrap_or_else(|| "unknown".into()),
        peer.name
    ))
    .with_data(json!({"reason": "filePut.unsupported"}))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "file_uploads_tests.rs"]
mod tests;
