//! Temporary image ownership for the authenticated terminal control channel.
//! Images of any size are accepted: bytes stream to a private file in bounded
//! chunks, and only the number of uploads is limited, never their size.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use crate::image_paste_file::{ImagePasteFile, WallClock};
use crate::image_paste_storage::ImagePasteStorage;
use base64::Engine;

pub const CAPABILITY: &str = "terminal-image-paste-v1";
pub const FILE_CAPABILITY: &str = "terminal-file-paste-v1";
pub(crate) const MAX_CHUNK_BYTES: usize = 48 * 1024;
const MAX_ENCODED_CHUNK_BYTES: usize = MAX_CHUNK_BYTES.div_ceil(3) * 4;
const MAX_ENTRIES: usize = 32;
pub(crate) const IMAGE_TTL: Duration = Duration::from_secs(600);
/// How long an upload may go without an accepted chunk before it expires.
/// Each chunk restarts it, so a large image on a slow link still finishes.
const UPLOAD_TTL: Duration = Duration::from_secs(120);
const UPLOAD_EXPIRY_SECS: u64 = UPLOAD_TTL.as_secs() + IMAGE_TTL.as_secs();
/// The most often a chunk rewrites the durable receipt's expiry. A refresh
/// writes `now + UPLOAD_TTL + IMAGE_TTL`, so the receipt outlasts the
/// in-memory upload deadline by IMAGE_TTL minus this (570 s): a sweep in any
/// daemon sharing the storage never finds a live upload expired.
const RECEIPT_REFRESH: Duration = Duration::from_secs(30);
const RETRY_DELAY: Duration = Duration::from_secs(1);

#[derive(Clone, PartialEq, Eq)]
pub struct ImagePasteOwner {
    pub client: u64,
    pub surface: u64,
    pub terminal: String,
    pub workspace: String,
    pub lease: String,
}

struct Upload {
    owner: ImagePasteOwner,
    file: ImagePasteFile,
    mime: Option<String>,
    size: usize,
    received: usize,
    committed: bool,
    delivery_in_flight: bool,
    cleanup_pending: bool,
    deadline: Instant,
    /// When the durable receipt's expiry was last written, on `clock`.
    receipt_written: u64,
}

#[derive(Default)]
struct State {
    uploads: HashMap<(u64, String), Upload>,
    recovery: Option<crate::image_paste_recovery::ImagePasteRecovery>,
    next_recovery: Option<Instant>,
    worker_wake_at: Option<Instant>,
    worker_started: bool,
    stopped: bool,
}

#[derive(Default)]
struct Shared {
    state: Mutex<State>,
    changed: Condvar,
}

pub struct ImagePasteStore {
    shared: Arc<Shared>,
    /// Reusable base64 decode scratch buffer to avoid allocating up to 48 KiB
    /// per chunk on large uploads without holding `shared.state` during decode.
    decode_scratch: Mutex<Vec<u8>>,
    /// The clock receipts are written in; recovery sweeps compare with it.
    clock: WallClock,
    /// The temporary directory holding the per-UID storage, when not the
    /// system one.
    temporary: Option<std::path::PathBuf>,
}

impl Default for ImagePasteStore {
    fn default() -> Self {
        Self::with_recovery(Some(crate::image_paste_recovery::ImagePasteRecovery::default()))
    }
}

#[inline]
fn lock_state(mutex: &Mutex<State>) -> MutexGuard<'_, State> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[inline]
fn add_duration(base: Instant, delta: Duration) -> Instant {
    base.checked_add(delta).unwrap_or(base)
}

/// Zero-allocation lookup in `uploads` (bounded to `MAX_ENTRIES = 32`).
#[inline]
fn find_upload_mut<'a>(
    uploads: &'a mut HashMap<(u64, String), Upload>,
    client: u64,
    id: &str,
) -> Option<&'a mut Upload> {
    uploads
        .iter_mut()
        .find(|((c, k), _)| *c == client && k.as_str() == id)
        .map(|(_, upload)| upload)
}

#[inline]
fn has_upload(uploads: &HashMap<(u64, String), Upload>, client: u64, id: &str) -> bool {
    uploads.keys().any(|(c, k)| *c == client && k.as_str() == id)
}

fn shell_quote(path: &str) -> String {
    if !path.contains('\'') {
        let mut quoted = String::with_capacity(path.len().saturating_add(2));
        quoted.push('\'');
        quoted.push_str(path);
        quoted.push('\'');
        return quoted;
    }
    let mut quoted = String::with_capacity(path.len().saturating_add(8));
    quoted.push('\'');
    for ch in path.chars() {
        if ch == '\'' {
            quoted.push_str("'\\''");
        } else {
            quoted.push(ch);
        }
    }
    quoted.push('\'');
    quoted
}

impl ImagePasteStore {
    fn with_recovery(recovery: Option<crate::image_paste_recovery::ImagePasteRecovery>) -> Self {
        let store = Self {
            shared: Arc::new(Shared::default()),
            decode_scratch: Mutex::new(Vec::new()),
            clock: WallClock::default(),
            temporary: None,
        };
        {
            let mut state = lock_state(&store.shared.state);
            state.recovery = recovery;
            if let Some(recovery) = &mut state.recovery {
                let delay = recovery.scan(&HashSet::new());
                state.next_recovery = Some(add_duration(Instant::now(), delay));
                let _ = store.start_worker(&mut state);
            }
        }
        store
    }

    /// A daemon whose storage lives below `temporary`, read with `clock`, and
    /// which runs no recovery sweep of its own.
    #[cfg(test)]
    fn with_storage(temporary: &std::path::Path, clock: WallClock) -> Self {
        let mut store = Self::with_recovery(None);
        store.clock = clock;
        store.temporary = Some(temporary.to_owned());
        store
    }

    fn start_worker(&self, state: &mut State) -> anyhow::Result<()> {
        if !state.worker_started {
            let shared = self.shared.clone();
            std::thread::Builder::new()
                .name("image-paste-expiry".into())
                .spawn(move || {
                    let mut state = lock_state(&shared.state);
                    while !state.stopped {
                        let now = Instant::now();
                        Self::reap(&mut state, now);
                        if state.next_recovery.is_some_and(|deadline| deadline <= now) {
                            let active: HashSet<_> = if state.uploads.is_empty() {
                                HashSet::new()
                            } else {
                                state
                                    .uploads
                                    .values()
                                    .map(|upload| upload.file.directory().to_owned())
                                    .collect()
                            };
                            if let Some(recovery) = &mut state.recovery {
                                let delay = recovery.scan(&active);
                                state.next_recovery = Some(add_duration(Instant::now(), delay));
                            }
                        }
                        let next_deadline = state
                            .uploads
                            .values()
                            .map(|upload| upload.deadline)
                            .chain(state.next_recovery)
                            .min();
                        state.worker_wake_at = next_deadline;
                        if let Some(deadline) = next_deadline {
                            let wait = deadline.saturating_duration_since(Instant::now());
                            state = shared
                                .changed
                                .wait_timeout(state, wait)
                                .unwrap_or_else(PoisonError::into_inner)
                                .0;
                        } else {
                            state =
                                shared.changed.wait(state).unwrap_or_else(PoisonError::into_inner);
                        }
                    }
                })
                .map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
            state.worker_started = true;
        }
        Ok(())
    }

    pub fn begin(
        &self,
        owner: ImagePasteOwner,
        id: &str,
        mime: &str,
        size: usize,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(valid_id(id), "image-invalid-request");
        anyhow::ensure!(size > 0, "image-size-limit");
        let filename =
            clipboard_filename(mime).ok_or_else(|| anyhow::anyhow!("image-type-rejected"))?;
        self.begin_named(owner, id, Some(mime), filename, size)
    }

    /// A regular file selected by the person. Only a basename is accepted;
    /// the daemon chooses the private directory and owns the file's lifetime.
    pub fn begin_file(
        &self,
        owner: ImagePasteOwner,
        id: &str,
        filename: &str,
        size: usize,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(valid_id(id), "image-invalid-request");
        anyhow::ensure!(ImagePasteFile::valid_filename(filename), "file-name-rejected");
        self.begin_named(owner, id, None, filename, size)
    }

    fn begin_named(
        &self,
        owner: ImagePasteOwner,
        id: &str,
        mime: Option<&str>,
        filename: &str,
        size: usize,
    ) -> anyhow::Result<()> {
        let mut state = lock_state(&self.shared.state);
        let now_inst = Instant::now();
        Self::reap(&mut state, now_inst);
        anyhow::ensure!(!has_upload(&state.uploads, owner.client, id), "image-duplicate-upload");
        let recovered = state.recovery.as_ref();
        anyhow::ensure!(
            recovered.is_none_or(|recovery| recovery.ready),
            "image-storage-unavailable"
        );
        let client_count =
            state.uploads.values().filter(|upload| upload.owner.client == owner.client).count();
        anyhow::ensure!(
            state
                .uploads
                .len()
                .saturating_add(recovered.map_or(0, |recovery| recovery.retained_count))
                < MAX_ENTRIES
                && client_count < 8,
            "image-capacity-limit"
        );
        let storage = match &self.temporary {
            Some(temporary) => ImagePasteStorage::at(temporary),
            None => ImagePasteStorage::open(),
        };
        let now = self.clock.now();
        let expires = Self::upload_expiry(now);
        let file = storage
            .and_then(|storage| ImagePasteFile::create_named_in(&storage, filename, expires))
            .map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
        self.start_worker(&mut state)?;
        state.uploads.insert(
            (owner.client, id.to_owned()),
            Upload {
                owner,
                file,
                mime: mime.map(str::to_owned),
                size,
                received: 0,
                committed: false,
                delivery_in_flight: false,
                cleanup_pending: false,
                deadline: add_duration(now_inst, UPLOAD_TTL),
                receipt_written: now,
            },
        );
        self.notify_if_earlier(&state, add_duration(now_inst, UPLOAD_TTL));
        Ok(())
    }

    pub fn append(
        &self,
        owner: &ImagePasteOwner,
        id: &str,
        offset: usize,
        encoded: &str,
    ) -> anyhow::Result<()> {
        anyhow::ensure!(encoded.len() <= MAX_ENCODED_CHUNK_BYTES, "image-size-limit");
        // Borrow the reusable scratch buffer if uncontended; fall back to a
        // fresh buffer on concurrent callers so decoding never blocks on I/O.
        let mut borrowed_scratch = self.decode_scratch.try_lock().ok();
        let mut fallback = Vec::new();
        let bytes = match borrowed_scratch.as_deref_mut() {
            Some(buf) => {
                buf.clear();
                buf
            }
            None => &mut fallback,
        };
        base64::engine::general_purpose::STANDARD
            .decode_vec(encoded, bytes)
            .map_err(|_| anyhow::anyhow!("image-invalid-request"))?;
        anyhow::ensure!(!bytes.is_empty() && bytes.len() <= MAX_CHUNK_BYTES, "image-size-limit");
        let mut state = lock_state(&self.shared.state);
        let now_inst = Instant::now();
        Self::reap(&mut state, now_inst);
        let upload = Self::upload(&mut state, owner, id)?;
        anyhow::ensure!(!upload.committed && offset == upload.received, "image-invalid-offset");
        anyhow::ensure!(
            bytes.len() <= upload.size.saturating_sub(upload.received),
            "image-size-limit"
        );
        // The in-memory deadline below only guards this daemon. Every daemon
        // of the user sweeps the shared storage by the durable receipt, so it
        // must cover this upload too. Refresh it before accepting the bytes,
        // so a failure leaves the offset unchanged, and at most once per
        // RECEIPT_REFRESH, so a fast upload is not one fsync per chunk.
        let now = self.clock.now();
        if now >= upload.receipt_written.saturating_add(RECEIPT_REFRESH.as_secs()) {
            upload
                .file
                .set_expiry(Self::upload_expiry(now))
                .map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
            upload.receipt_written = now;
        }
        upload.file.append(bytes).map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
        upload.received = upload.received.saturating_add(bytes.len());
        upload.deadline = add_duration(now_inst, UPLOAD_TTL);
        Ok(())
    }

    /// Publishes once, directly through the terminal owner's paste primitive.
    /// No remote path is accepted from or returned to the client.
    pub fn commit(
        &self,
        owner: &ImagePasteOwner,
        id: &str,
        paste: impl FnOnce(&str) -> std::io::Result<()>,
    ) -> anyhow::Result<()> {
        let mut state = lock_state(&self.shared.state);
        let now_inst = Instant::now();
        Self::reap(&mut state, now_inst);
        let upload = Self::upload(&mut state, owner, id)?;
        anyhow::ensure!(!upload.committed, "image-already-pasted");
        anyhow::ensure!(upload.received == upload.size, "image-incomplete");
        if let Some(mime) = &upload.mime {
            let (header, len) = upload
                .file
                .header_bytes()
                .map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
            let slice = header.get(..len).unwrap_or(&[]);
            anyhow::ensure!(matches_mime(mime, slice), "image-type-rejected");
        }
        let path = upload.file.path().map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
        let path = path.to_str().ok_or_else(|| anyhow::anyhow!("image-storage-unavailable"))?;
        let quoted = shell_quote(path);
        // A crash after this point leaves recovery to remove the image: give
        // the agent its full reading time from now, not from upload creation.
        upload
            .file
            .set_expiry(self.clock.now().saturating_add(IMAGE_TTL.as_secs()))
            .map_err(|_| anyhow::anyhow!("image-storage-unavailable"))?;
        // Input delivery can fail after a partial write. Retain the readable file
        // until TTL and never automatically retry an ambiguous paste.
        upload.committed = true;
        upload.delivery_in_flight = true;
        let commit_deadline = add_duration(Instant::now(), IMAGE_TTL);
        upload.deadline = commit_deadline;
        self.notify_if_earlier(&state, commit_deadline);
        drop(state);

        // The PTY or host attachment may block while accepting the bracketed
        // paste. Do not hold the store mutex across that I/O.
        let result = paste(&quoted).map_err(|_| anyhow::anyhow!("image-paste-uncertain"));

        let mut state = lock_state(&self.shared.state);
        let after = Instant::now();
        if let Some(upload) = find_upload_mut(&mut state.uploads, owner.client, id) {
            upload.delivery_in_flight = false;
            if upload.cleanup_pending {
                upload.deadline = after;
            }
        }
        // A terminal close may have requested cleanup while delivery was in
        // flight. Reap now that it is safe to unlink the owned file.
        Self::reap(&mut state, after);
        self.notify_if_any_earlier(&state);
        result
    }

    /// The durable expiry of an upload whose receipt is written at `now`:
    /// its whole transfer window, then the reading time after a commit there.
    /// The receipt is refreshed while chunks arrive, so it never falls behind
    /// the in-memory deadline by more than RECEIPT_REFRESH.
    #[inline]
    fn notify_if_earlier(&self, state: &State, deadline: Instant) {
        if state.worker_started && state.worker_wake_at.is_none_or(|wake| deadline < wake) {
            self.shared.changed.notify_one();
        }
    }

    #[inline]
    fn notify_if_any_earlier(&self, state: &State) {
        if !state.worker_started {
            return;
        }
        let Some(wake) = state.worker_wake_at else {
            if !state.uploads.is_empty() {
                self.shared.changed.notify_one();
            }
            return;
        };
        if state.uploads.values().any(|upload| upload.deadline < wake) {
            self.shared.changed.notify_one();
        }
    }

    fn upload_expiry(now: u64) -> u64 {
        now.saturating_add(UPLOAD_EXPIRY_SECS)
    }

    pub fn cancel(&self, owner: &ImagePasteOwner, id: &str) -> anyhow::Result<()> {
        let mut state = lock_state(&self.shared.state);
        let now = Instant::now();
        if let Some(upload) = find_upload_mut(&mut state.uploads, owner.client, id) {
            anyhow::ensure!(&upload.owner == owner, "image-owner-mismatch");
            anyhow::ensure!(!upload.committed, "image-already-pasted");
            upload.cleanup_pending = true;
            upload.deadline = now;
        }
        Self::reap(&mut state, now);
        self.notify_if_any_earlier(&state);
        Ok(())
    }

    pub fn disconnect(&self, client: u64) {
        let mut state = lock_state(&self.shared.state);
        let now = Instant::now();
        for upload in state
            .uploads
            .values_mut()
            .filter(|upload| upload.owner.client == client && !upload.committed)
        {
            upload.cleanup_pending = true;
            upload.deadline = now;
        }
        Self::reap(&mut state, now);
        self.notify_if_any_earlier(&state);
    }

    pub fn close_terminal(&self, terminal: &str) {
        let mut state = lock_state(&self.shared.state);
        let now = Instant::now();
        for upload in state.uploads.values_mut().filter(|upload| upload.owner.terminal == terminal)
        {
            upload.cleanup_pending = true;
            upload.deadline = now;
        }
        Self::reap(&mut state, now);
        self.notify_if_any_earlier(&state);
    }

    fn upload<'a>(
        state: &'a mut State,
        owner: &ImagePasteOwner,
        id: &str,
    ) -> anyhow::Result<&'a mut Upload> {
        let upload = find_upload_mut(&mut state.uploads, owner.client, id)
            .ok_or_else(|| anyhow::anyhow!("image-upload-expired"))?;
        anyhow::ensure!(&upload.owner == owner, "image-owner-mismatch");
        anyhow::ensure!(!upload.cleanup_pending, "image-upload-expired");
        Ok(upload)
    }

    fn reap(state: &mut State, now: Instant) {
        if state.uploads.is_empty() {
            return;
        }
        state.uploads.retain(|_, upload| {
            if upload.deadline > now {
                return true;
            }
            upload.cleanup_pending = true;
            if upload.delivery_in_flight {
                // Keep the file and reservation until the terminal write
                // returns. Removing it here could race the reader or cause a
                // partial paste to reference a vanished path.
                upload.deadline = add_duration(now, RETRY_DELAY);
                return true;
            }
            if upload.file.remove_owned() {
                return false;
            }
            // A failed deletion still occupies disk. Keep the full reservation
            // charged and prohibit append/commit until cleanup succeeds.
            upload.deadline = add_duration(now, RETRY_DELAY);
            true
        });
    }
}

impl Drop for ImagePasteStore {
    fn drop(&mut self) {
        let mut state = lock_state(&self.shared.state);
        state.uploads.clear();
        state.stopped = true;
        self.shared.changed.notify_one();
    }
}

fn valid_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn clipboard_filename(mime: &str) -> Option<&'static str> {
    match mime {
        "image/png" => Some("clipboard.png"),
        "image/jpeg" => Some("clipboard.jpg"),
        "image/gif" => Some("clipboard.gif"),
        "image/webp" => Some("clipboard.webp"),
        _ => None,
    }
}

pub(crate) fn matches_mime(mime: &str, bytes: &[u8]) -> bool {
    match mime {
        "image/png" => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        "image/jpeg" => bytes.starts_with(b"\xff\xd8\xff"),
        "image/gif" => bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a"),
        "image/webp" => bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WEBP"),
        _ => false,
    }
}

#[cfg(test)]
#[path = "image_paste_tests.rs"]
mod tests;
