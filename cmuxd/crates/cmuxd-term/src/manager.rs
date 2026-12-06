use crate::osc::{ClipboardEvent, OscDelta, OscState, PromptMarker, TerminalNotification};
use crate::pty::{PtyProcess, PtySession, PtySpawnSpec};
use crate::screen::{
    DEFAULT_MAX_SCROLLBACK, ScreenDelta, ScreenSnapshot, TerminalModes, TerminalScreen,
};
use cmuxd_proto::TerminalId;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU16, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::JoinHandle;
use tokio::sync::broadcast;

/// Bounded raw byte output ring per terminal (256 KiB default) to protect daemon RSS.
pub const DEFAULT_BYTE_RING_CAP: usize = 256 * 1024;

/// Live chunk broadcast whenever a terminal emits output bytes.
#[derive(Debug, Clone)]
pub struct TerminalOutputChunk {
    pub terminal_id: TerminalId,
    pub seq: u64,
    pub offset: u64,
    pub bytes: Vec<u8>,
}

/// Structured terminal metadata & lifecycle event broadcast for subscribers and UI overlays.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum TerminalMetaEvent {
    TitleChanged {
        terminal_id: TerminalId,
        title: String,
    },
    CwdChanged {
        terminal_id: TerminalId,
        cwd: String,
    },
    Notification {
        terminal_id: TerminalId,
        notification: TerminalNotification,
    },
    Clipboard {
        terminal_id: TerminalId,
        clipboard: ClipboardEvent,
    },
    Prompt {
        terminal_id: TerminalId,
        marker: PromptMarker,
    },
    Bell {
        terminal_id: TerminalId,
    },
    Resized {
        terminal_id: TerminalId,
        cols: u16,
        rows: u16,
    },
    Exited {
        terminal_id: TerminalId,
        exit_code: Option<i32>,
    },
}

/// Summary metadata for a managed terminal session (read lock-free with respect to screen/PTY).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TerminalInfo {
    pub terminal_id: TerminalId,
    pub pid: i32,
    pub cols: u16,
    pub rows: u16,
    pub alive: bool,
    pub exit_code: Option<i32>,
    pub backend: String,
    pub output_seq: u64,
    pub output_bytes: u64,
}

struct SessionInner {
    pty: Mutex<Box<dyn PtySession>>,
    screen: Mutex<Box<dyn TerminalScreen>>,
    byte_ring: Mutex<VecDeque<u8>>,
    byte_ring_cap: usize,
    pid: i32,
    backend: &'static str,
    cols: AtomicU16,
    rows: AtomicU16,
    output_seq: AtomicU64,
    output_bytes: AtomicU64,
    alive: AtomicBool,
    exit_code: Mutex<Option<i32>>,
    shutdown: Arc<AtomicBool>,
}

struct ManagedTerminal {
    id: TerminalId,
    inner: Arc<SessionInner>,
    reader: Mutex<Option<JoinHandle<()>>>,
}

/// Concurrent manager owning live cross-platform terminal sessions, screens, and broadcasts.
pub struct TerminalManager {
    sessions: Mutex<BTreeMap<TerminalId, Arc<ManagedTerminal>>>,
    next_counter: AtomicU64,
    tx: broadcast::Sender<TerminalOutputChunk>,
    meta_tx: broadcast::Sender<TerminalMetaEvent>,
    max_scrollback: usize,
    byte_ring_cap: usize,
}

impl Default for TerminalManager {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_SCROLLBACK, DEFAULT_BYTE_RING_CAP)
    }
}

impl TerminalManager {
    pub fn new(max_scrollback: usize, byte_ring_cap: usize) -> Self {
        let (tx, _) = broadcast::channel(256);
        let (meta_tx, _) = broadcast::channel(512);
        Self {
            sessions: Mutex::new(BTreeMap::new()),
            next_counter: AtomicU64::new(1),
            tx,
            meta_tx,
            max_scrollback: max_scrollback.max(32),
            byte_ring_cap: byte_ring_cap.max(4096),
        }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<TerminalOutputChunk> {
        self.tx.subscribe()
    }

    pub fn subscribe_meta(&self) -> broadcast::Receiver<TerminalMetaEvent> {
        self.meta_tx.subscribe()
    }

    pub fn spawn(
        &self,
        terminal_id: Option<TerminalId>,
        spec: PtySpawnSpec,
    ) -> io::Result<TerminalInfo> {
        let id = terminal_id.unwrap_or_else(|| {
            let n = self.next_counter.fetch_add(1, Ordering::Relaxed);
            TerminalId::from_counter(n)
        });

        let cols = spec.cols.max(1);
        let rows = spec.rows.max(1);
        let screen = make_production_screen(cols, rows, self.max_scrollback)?;
        let backend = screen.backend_name();
        let pty = PtyProcess::spawn(&spec)?;
        let pid = pty.child_pid();
        let shutdown = Arc::new(AtomicBool::new(false));

        let inner = Arc::new(SessionInner {
            pty: Mutex::new(Box::new(pty)),
            screen: Mutex::new(screen),
            byte_ring: Mutex::new(VecDeque::with_capacity(self.byte_ring_cap.min(32_768))),
            byte_ring_cap: self.byte_ring_cap,
            pid,
            backend,
            cols: AtomicU16::new(cols),
            rows: AtomicU16::new(rows),
            output_seq: AtomicU64::new(0),
            output_bytes: AtomicU64::new(0),
            alive: AtomicBool::new(true),
            exit_code: Mutex::new(None),
            shutdown: Arc::clone(&shutdown),
        });

        let out_inner = Arc::clone(&inner);
        let out_id = id.clone();
        let out_tx = self.tx.clone();
        let out_meta_tx = self.meta_tx.clone();
        let exit_inner = Arc::clone(&inner);
        let exit_id = id.clone();
        let exit_meta_tx = self.meta_tx.clone();

        let handle = lock_unpoison(&inner.pty).spawn_reader(
            format!("cmuxd-pty-{id}"),
            shutdown,
            Box::new(move |chunk| {
                handle_output_chunk(&out_id, &out_inner, &out_tx, &out_meta_tx, chunk);
            }),
            Box::new(move |code| {
                let resolved = if let Some(c) = code {
                    Some(c)
                } else if !exit_inner.shutdown.load(Ordering::SeqCst) {
                    lock_unpoison(&exit_inner.pty).try_wait()
                } else {
                    None
                };
                if let Some(c) = resolved {
                    *lock_unpoison(&exit_inner.exit_code) = Some(c);
                }
                exit_inner.alive.store(false, Ordering::SeqCst);
                let _ = exit_meta_tx.send(TerminalMetaEvent::Exited {
                    terminal_id: exit_id.clone(),
                    exit_code: resolved,
                });
            }),
        )?;

        let managed = Arc::new(ManagedTerminal {
            id: id.clone(),
            inner,
            reader: Mutex::new(Some(handle)),
        });

        lock_unpoison(&self.sessions).insert(id.clone(), managed);

        Ok(TerminalInfo {
            terminal_id: id,
            pid,
            cols,
            rows,
            alive: true,
            exit_code: None,
            backend: backend.to_string(),
            output_seq: 0,
            output_bytes: 0,
        })
    }

    pub fn write(&self, id: &TerminalId, bytes: &[u8]) -> io::Result<()> {
        let sess = self.get(id)?;
        lock_unpoison(&sess.inner.pty).write_all(bytes)
    }

    pub fn resize(&self, id: &TerminalId, cols: u16, rows: u16) -> io::Result<()> {
        let cols = cols.max(1);
        let rows = rows.max(1);
        let sess = self.get(id)?;
        lock_unpoison(&sess.inner.pty).resize(cols, rows)?;
        lock_unpoison(&sess.inner.screen).resize(cols, rows);
        sess.inner.cols.store(cols, Ordering::SeqCst);
        sess.inner.rows.store(rows, Ordering::SeqCst);
        let _ = self.meta_tx.send(TerminalMetaEvent::Resized {
            terminal_id: id.clone(),
            cols,
            rows,
        });
        Ok(())
    }

    pub fn snapshot(&self, id: &TerminalId) -> io::Result<ScreenSnapshot> {
        let sess = self.get(id)?;
        let snap = lock_unpoison(&sess.inner.screen).snapshot();
        Ok(snap)
    }

    pub fn delta_snapshot(&self, id: &TerminalId) -> io::Result<ScreenDelta> {
        let sess = self.get(id)?;
        let delta = lock_unpoison(&sess.inner.screen).delta_snapshot();
        Ok(delta)
    }

    pub fn modes(&self, id: &TerminalId) -> io::Result<TerminalModes> {
        let sess = self.get(id)?;
        let modes = lock_unpoison(&sess.inner.screen).modes();
        Ok(modes)
    }

    pub fn osc_state(&self, id: &TerminalId) -> io::Result<OscState> {
        let sess = self.get(id)?;
        let state = lock_unpoison(&sess.inner.screen).osc_state();
        Ok(state)
    }

    pub fn vt_replay_bytes(&self, id: &TerminalId, max_bytes: usize) -> io::Result<(Vec<u8>, u64)> {
        let sess = self.get(id)?;
        let bytes = lock_unpoison(&sess.inner.screen).vt_replay_bytes(max_bytes);
        let offset = sess.inner.output_bytes.load(Ordering::SeqCst);
        Ok((bytes, offset))
    }

    pub fn read_tail_bytes(&self, id: &TerminalId, max_bytes: usize) -> io::Result<Vec<u8>> {
        let sess = self.get(id)?;
        let ring = lock_unpoison(&sess.inner.byte_ring);
        let take = ring.len().min(max_bytes);
        let skip = ring.len() - take;
        Ok(ring.iter().skip(skip).copied().collect())
    }

    pub fn scrollback_tail(&self, id: &TerminalId, max_lines: usize) -> io::Result<Vec<String>> {
        let sess = self.get(id)?;
        let lines = lock_unpoison(&sess.inner.screen).scrollback_tail(max_lines);
        Ok(lines)
    }

    pub fn info(&self, id: &TerminalId) -> io::Result<TerminalInfo> {
        let sess = self.get(id)?;
        Ok(session_info(&sess))
    }

    pub fn list(&self) -> Vec<TerminalInfo> {
        let map = lock_unpoison(&self.sessions);
        map.values().map(|s| session_info(s)).collect()
    }

    pub fn close(&self, id: &TerminalId) -> io::Result<Option<i32>> {
        let sess = lock_unpoison(&self.sessions)
            .remove(id)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("terminal {id}")))?;
        sess.inner.shutdown.store(true, Ordering::SeqCst);
        let code = lock_unpoison(&sess.inner.pty).terminate_and_reap();
        *lock_unpoison(&sess.inner.exit_code) = code;
        sess.inner.alive.store(false, Ordering::SeqCst);
        if let Some(handle) = lock_unpoison(&sess.reader).take() {
            let _ = handle.join();
        }
        Ok(code)
    }

    pub fn close_all(&self) {
        let ids: Vec<TerminalId> = lock_unpoison(&self.sessions).keys().cloned().collect();
        for id in ids {
            let _ = self.close(&id);
        }
    }

    fn get(&self, id: &TerminalId) -> io::Result<Arc<ManagedTerminal>> {
        lock_unpoison(&self.sessions)
            .get(id)
            .cloned()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("terminal {id}")))
    }
}

impl Drop for TerminalManager {
    fn drop(&mut self) {
        self.close_all();
    }
}

fn lock_unpoison<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn handle_output_chunk(
    terminal_id: &TerminalId,
    inner: &SessionInner,
    tx: &broadcast::Sender<TerminalOutputChunk>,
    meta_tx: &broadcast::Sender<TerminalMetaEvent>,
    chunk: &[u8],
) {
    let (osc_delta, replies) = {
        let mut scr = lock_unpoison(&inner.screen);
        let delta = scr.feed(chunk);
        let replies = scr.take_pty_replies();
        (delta, replies)
    };

    // Write terminal query replies (DSR/CPR/DA/XTVERSION) back outside screen lock.
    if !replies.is_empty() {
        let mut pty = lock_unpoison(&inner.pty);
        for rep in replies {
            let _ = pty.write_all(&rep);
        }
    }

    // Bulk bounded append into raw byte ring.
    {
        let mut ring = lock_unpoison(&inner.byte_ring);
        let cap = inner.byte_ring_cap;
        if chunk.len() >= cap {
            ring.clear();
            ring.extend(&chunk[chunk.len() - cap..]);
        } else {
            let overflow = (ring.len() + chunk.len()).saturating_sub(cap);
            if overflow > 0 {
                ring.drain(0..overflow);
            }
            ring.extend(chunk);
        }
    }

    let offset = inner
        .output_bytes
        .fetch_add(chunk.len() as u64, Ordering::SeqCst)
        + chunk.len() as u64;
    let seq = inner.output_seq.fetch_add(1, Ordering::SeqCst) + 1;
    if tx.receiver_count() > 0 {
        let _ = tx.send(TerminalOutputChunk {
            terminal_id: terminal_id.clone(),
            seq,
            offset,
            bytes: chunk.to_vec(),
        });
    }

    emit_osc_meta(terminal_id, meta_tx, osc_delta);
}

fn emit_osc_meta(
    terminal_id: &TerminalId,
    meta_tx: &broadcast::Sender<TerminalMetaEvent>,
    delta: OscDelta,
) {
    if meta_tx.receiver_count() == 0 {
        return;
    }
    if let Some(title) = delta.title_changed {
        let _ = meta_tx.send(TerminalMetaEvent::TitleChanged {
            terminal_id: terminal_id.clone(),
            title,
        });
    }
    if let Some(cwd) = delta.cwd_changed {
        let _ = meta_tx.send(TerminalMetaEvent::CwdChanged {
            terminal_id: terminal_id.clone(),
            cwd,
        });
    }
    for notification in delta.notifications {
        let _ = meta_tx.send(TerminalMetaEvent::Notification {
            terminal_id: terminal_id.clone(),
            notification,
        });
    }
    for clipboard in delta.clipboard {
        let _ = meta_tx.send(TerminalMetaEvent::Clipboard {
            terminal_id: terminal_id.clone(),
            clipboard,
        });
    }
    for marker in delta.prompts {
        let _ = meta_tx.send(TerminalMetaEvent::Prompt {
            terminal_id: terminal_id.clone(),
            marker,
        });
    }
    for _ in 0..delta.bells {
        let _ = meta_tx.send(TerminalMetaEvent::Bell {
            terminal_id: terminal_id.clone(),
        });
    }
}

fn session_info(sess: &ManagedTerminal) -> TerminalInfo {
    TerminalInfo {
        terminal_id: sess.id.clone(),
        pid: sess.inner.pid,
        cols: sess.inner.cols.load(Ordering::Relaxed),
        rows: sess.inner.rows.load(Ordering::Relaxed),
        alive: sess.inner.alive.load(Ordering::SeqCst),
        exit_code: *lock_unpoison(&sess.inner.exit_code),
        backend: sess.inner.backend.to_string(),
        output_seq: sess.inner.output_seq.load(Ordering::SeqCst),
        output_bytes: sess.inner.output_bytes.load(Ordering::SeqCst),
    }
}

fn make_production_screen(
    cols: u16,
    rows: u16,
    max_scrollback: usize,
) -> io::Result<Box<dyn TerminalScreen>> {
    #[cfg(feature = "ghostty")]
    {
        let _ = max_scrollback;
        let g = crate::ghostty_backend::GhosttyScreen::new(
            cols,
            rows,
            crate::screen::DEFAULT_GHOSTTY_SCROLLBACK_BYTES,
        )
        .map_err(io::Error::other)?;
        Ok(Box::new(g))
    }
    #[cfg(not(feature = "ghostty"))]
    {
        Ok(Box::new(crate::screen::PlainAnsiScreen::new(
            cols,
            rows,
            max_scrollback,
        )))
    }
}
