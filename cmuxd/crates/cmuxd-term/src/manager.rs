use crate::colors::{DefaultColors, TerminalColors};
use crate::manager_io::handle_output_chunk;
use crate::osc::{ClipboardEvent, OscState, PromptMarker, TerminalNotification};
use crate::persist::{PersistSig, TerminalRestoreSeed, apply_restore_seed};
use crate::pty::{
    DEFAULT_CELL_HEIGHT_PX, DEFAULT_CELL_WIDTH_PX, ForegroundProcessInfo, PtyProcess, PtySession,
    PtySpawnSpec,
};
use crate::screen::{
    DEFAULT_MAX_SCROLLBACK, ScreenDelta, ScreenSnapshot, TerminalModes, TerminalScreen,
};
use crate::session_attach::TerminalSizeStateEvent;
use crate::sizing::TerminalSizingSession;
use crate::tap::{AttachFrame, AttachTap, SnapshotStreamPosition};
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

/// Live chunk broadcast whenever a terminal emits output bytes (for non-attached subscribers).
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

pub(crate) struct SessionInner {
    pub(crate) pty: Mutex<Box<dyn PtySession>>,
    pub(crate) screen: Mutex<Box<dyn TerminalScreen>>,
    pub(crate) taps: Mutex<Vec<AttachTap>>,
    pub(crate) position: SnapshotStreamPosition,
    pub(crate) sizing: Mutex<TerminalSizingSession>,
    pub(crate) cell_px: Mutex<(u16, u16)>,
    pub(crate) last_attach_colors: Mutex<Option<TerminalColors>>,
    pub(crate) byte_ring: Mutex<VecDeque<u8>>,
    pub(crate) byte_ring_cap: usize,
    pub(crate) pid: i32,
    pub(crate) spawn_command: Option<String>,
    pub(crate) backend: &'static str,
    pub(crate) cols: AtomicU16,
    pub(crate) rows: AtomicU16,
    pub(crate) output_seq: AtomicU64,
    pub(crate) output_bytes: AtomicU64,
    pub(crate) alive: AtomicBool,
    pub(crate) exit_code: Mutex<Option<i32>>,
    pub(crate) last_persisted_sig: Mutex<Option<PersistSig>>,
    pub(crate) shutdown: Arc<AtomicBool>,
}

pub(crate) struct ManagedTerminal {
    pub(crate) id: TerminalId,
    pub(crate) inner: Arc<SessionInner>,
    pub(crate) reader: Mutex<Option<JoinHandle<()>>>,
}

/// Concurrent manager owning live cross-platform terminal sessions, screens, taps, and sizing.
pub struct TerminalManager {
    pub(crate) sessions: Mutex<BTreeMap<TerminalId, Arc<ManagedTerminal>>>,
    pub(crate) default_colors: Arc<Mutex<DefaultColors>>,
    pub(crate) default_cell_px: Mutex<(u16, u16)>,
    next_counter: AtomicU64,
    pub(crate) tx: broadcast::Sender<TerminalOutputChunk>,
    pub(crate) meta_tx: broadcast::Sender<TerminalMetaEvent>,
    pub(crate) size_tx: broadcast::Sender<TerminalSizeStateEvent>,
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
        let (size_tx, _) = broadcast::channel(512);
        Self {
            sessions: Mutex::new(BTreeMap::new()),
            default_colors: Arc::new(Mutex::new(DefaultColors::default())),
            default_cell_px: Mutex::new((DEFAULT_CELL_WIDTH_PX, DEFAULT_CELL_HEIGHT_PX)),
            next_counter: AtomicU64::new(1),
            tx,
            meta_tx,
            size_tx,
            max_scrollback: max_scrollback.max(32),
            byte_ring_cap: byte_ring_cap.max(4096),
        }
    }

    /// Advance the auto-ID counter so new terminals never collide with persisted IDs after restart.
    pub fn seed_counter(&self, min_next: u64) {
        self.next_counter
            .fetch_max(min_next.max(1), Ordering::SeqCst);
    }

    pub fn subscribe(&self) -> broadcast::Receiver<TerminalOutputChunk> {
        self.tx.subscribe()
    }

    pub fn subscribe_meta(&self) -> broadcast::Receiver<TerminalMetaEvent> {
        self.meta_tx.subscribe()
    }

    pub fn subscribe_size_state(&self) -> broadcast::Receiver<TerminalSizeStateEvent> {
        self.size_tx.subscribe()
    }

    pub fn spawn(
        &self,
        terminal_id: Option<TerminalId>,
        spec: PtySpawnSpec,
    ) -> io::Result<TerminalInfo> {
        self.spawn_with_seed(terminal_id, spec, None)
    }

    pub fn spawn_with_seed(
        &self,
        terminal_id: Option<TerminalId>,
        spec: PtySpawnSpec,
        seed: Option<TerminalRestoreSeed>,
    ) -> io::Result<TerminalInfo> {
        let id = terminal_id.unwrap_or_else(|| {
            let n = self.next_counter.fetch_add(1, Ordering::Relaxed);
            TerminalId::from_counter(n)
        });

        let cols = spec.cols.max(1);
        let rows = spec.rows.max(1);
        let (def_w, def_h) = *lock_unpoison(&self.default_cell_px);
        let cell_w = if spec.cell_width_px == DEFAULT_CELL_WIDTH_PX {
            def_w.max(1)
        } else {
            spec.cell_width_px.max(1)
        };
        let cell_h = if spec.cell_height_px == DEFAULT_CELL_HEIGHT_PX {
            def_h.max(1)
        } else {
            spec.cell_height_px.max(1)
        };
        let mut effective_spec = spec;
        effective_spec.cell_width_px = cell_w;
        effective_spec.cell_height_px = cell_h;
        let defaults = *lock_unpoison(&self.default_colors);
        let (seed_cols, seed_rows) = seed
            .as_ref()
            .filter(|s| !s.vt_bytes.is_empty())
            .map(|s| (s.meta.cols.max(1), s.meta.rows.max(1)))
            .unwrap_or((cols, rows));
        let mut screen =
            make_production_screen(seed_cols, seed_rows, self.max_scrollback, defaults)?;
        let _ = screen.resize_with_pixels(seed_cols, seed_rows, cell_w, cell_h);
        let mut byte_ring = VecDeque::with_capacity(self.byte_ring_cap.min(32_768));
        if let Some(ref restore) = seed {
            apply_restore_seed(
                screen.as_mut(),
                &mut byte_ring,
                self.byte_ring_cap,
                cols,
                rows,
                cell_w,
                cell_h,
                restore,
            );
        }
        let backend = screen.backend_name();
        let spawn_command = if !effective_spec.args.is_empty() {
            let mut parts = Vec::with_capacity(effective_spec.args.len() + 1);
            parts.push(effective_spec.program.clone());
            parts.extend(effective_spec.args.iter().cloned());
            Some(parts.join(" "))
        } else {
            None
        };
        let pty = PtyProcess::spawn(&effective_spec)?;
        let pid = pty.child_pid();
        let shutdown = Arc::new(AtomicBool::new(false));

        let inner = Arc::new(SessionInner {
            pty: Mutex::new(Box::new(pty)),
            screen: Mutex::new(screen),
            taps: Mutex::new(Vec::new()),
            position: SnapshotStreamPosition::default(),
            sizing: Mutex::new(TerminalSizingSession::new(cols, rows)),
            cell_px: Mutex::new((cell_w, cell_h)),
            last_attach_colors: Mutex::new(None),
            byte_ring: Mutex::new(byte_ring),
            byte_ring_cap: self.byte_ring_cap,
            pid,
            spawn_command,
            backend,
            cols: AtomicU16::new(cols),
            rows: AtomicU16::new(rows),
            output_seq: AtomicU64::new(0),
            output_bytes: AtomicU64::new(0),
            alive: AtomicBool::new(true),
            exit_code: Mutex::new(None),
            last_persisted_sig: Mutex::new(None),
            shutdown: Arc::clone(&shutdown),
        });

        let out_inner = Arc::clone(&inner);
        let out_id = id.clone();
        let out_tx = self.tx.clone();
        let out_meta_tx = self.meta_tx.clone();
        let out_defaults = Arc::clone(&self.default_colors);
        let exit_inner = Arc::clone(&inner);
        let exit_id = id.clone();
        let exit_meta_tx = self.meta_tx.clone();

        let handle = lock_unpoison(&inner.pty).spawn_reader(
            format!("cmuxd-pty-{id}"),
            shutdown,
            Box::new(move |chunk| {
                handle_output_chunk(
                    &out_id,
                    &out_inner,
                    &out_defaults,
                    &out_tx,
                    &out_meta_tx,
                    chunk,
                );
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
                broadcast_tap_frame(&exit_inner, AttachFrame::Exited);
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
        let sess = self.get(id)?;
        let (cw, ch) = *lock_unpoison(&sess.inner.cell_px);
        let _ = self.commit_geometry(id, &sess.inner, cols, rows, cw, ch)?;
        Ok(())
    }

    pub fn resize_with_pixels(
        &self,
        id: &TerminalId,
        cols: u16,
        rows: u16,
        cell_width_px: u16,
        cell_height_px: u16,
    ) -> io::Result<bool> {
        let sess = self.get(id)?;
        self.commit_geometry(
            id,
            &sess.inner,
            cols,
            rows,
            cell_width_px.max(1),
            cell_height_px.max(1),
        )
    }

    pub fn snapshot(&self, id: &TerminalId) -> io::Result<ScreenSnapshot> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).snapshot())
    }

    pub fn delta_snapshot(&self, id: &TerminalId) -> io::Result<ScreenDelta> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).delta_snapshot())
    }

    pub fn modes(&self, id: &TerminalId) -> io::Result<TerminalModes> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).modes())
    }

    pub fn osc_state(&self, id: &TerminalId) -> io::Result<OscState> {
        let sess = self.get(id)?;
        Ok(lock_unpoison(&sess.inner.screen).osc_state())
    }

    pub fn vt_replay_bytes(&self, id: &TerminalId, max_bytes: usize) -> io::Result<(Vec<u8>, u64)> {
        let sess = self.get(id)?;
        let bytes = lock_unpoison(&sess.inner.screen).vt_replay_bytes(max_bytes);
        let offset = sess.inner.output_bytes.load(Ordering::SeqCst);
        Ok((bytes, offset))
    }

    pub fn vt_replay_bundle(&self, id: &TerminalId) -> io::Result<crate::replay::VtReplayBundle> {
        let sess = self.get(id)?;
        let defaults = *lock_unpoison(&self.default_colors);
        lock_unpoison(&sess.inner.screen)
            .vt_replay_bundle(crate::replay::VT_REPLAY_MAX_BYTES, defaults)
            .map_err(io::Error::other)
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
        Ok(lock_unpoison(&sess.inner.screen).scrollback_tail(max_lines))
    }

    pub fn info(&self, id: &TerminalId) -> io::Result<TerminalInfo> {
        let sess = self.get(id)?;
        Ok(session_info(&sess))
    }

    pub fn process_info(
        &self,
        id: &TerminalId,
    ) -> io::Result<(ForegroundProcessInfo, Option<String>)> {
        let sess = self.get(id)?;
        let fg = lock_unpoison(&sess.inner.pty).foreground_process();
        Ok((fg, sess.inner.spawn_command.clone()))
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
        let existing = *lock_unpoison(&sess.inner.exit_code);
        let reaped = if existing.is_some() {
            existing
        } else {
            lock_unpoison(&sess.inner.pty).terminate_and_reap()
        };
        if let Some(code) = reaped {
            *lock_unpoison(&sess.inner.exit_code) = Some(code);
        }
        sess.inner.alive.store(false, Ordering::SeqCst);
        broadcast_tap_frame(&sess.inner, AttachFrame::Exited);
        if let Some(handle) = lock_unpoison(&sess.reader).take() {
            let _ = handle.join();
        }
        let final_code = (*lock_unpoison(&sess.inner.exit_code)).or(reaped);
        Ok(final_code)
    }

    pub fn close_all(&self) {
        let removed: Vec<Arc<ManagedTerminal>> = {
            let mut map = lock_unpoison(&self.sessions);
            let keys: Vec<TerminalId> = map.keys().cloned().collect();
            keys.into_iter().filter_map(|k| map.remove(&k)).collect()
        };
        if removed.is_empty() {
            return;
        }
        for sess in &removed {
            sess.inner.shutdown.store(true, Ordering::SeqCst);
            sess.inner.alive.store(false, Ordering::SeqCst);
            broadcast_tap_frame(&sess.inner, AttachFrame::Exited);
        }
        let handles: Vec<_> = removed
            .into_iter()
            .map(|sess| {
                std::thread::spawn(move || {
                    let existing = *lock_unpoison(&sess.inner.exit_code);
                    if existing.is_none() {
                        let code = lock_unpoison(&sess.inner.pty).terminate_and_reap();
                        if let Some(c) = code {
                            *lock_unpoison(&sess.inner.exit_code) = Some(c);
                        }
                    }
                    if let Some(h) = lock_unpoison(&sess.reader).take() {
                        let _ = h.join();
                    }
                })
            })
            .collect();
        for h in handles {
            let _ = h.join();
        }
    }

    pub(crate) fn get(&self, id: &TerminalId) -> io::Result<Arc<ManagedTerminal>> {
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

pub(crate) fn lock_unpoison<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

pub(crate) fn flush_pty_replies(inner: &SessionInner, replies: Vec<Vec<u8>>) {
    if replies.is_empty() || !inner.alive.load(Ordering::Acquire) {
        return;
    }
    let mut pty = lock_unpoison(&inner.pty);
    for rep in replies {
        let _ = pty.write_all(&rep);
    }
}

pub(crate) fn broadcast_tap_frame(inner: &SessionInner, frame: AttachFrame) {
    let mut taps = lock_unpoison(&inner.taps);
    taps.retain(|tap| tap.try_send(frame.clone()));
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
    defaults: DefaultColors,
) -> io::Result<Box<dyn TerminalScreen>> {
    #[cfg(feature = "ghostty")]
    {
        let _ = max_scrollback;
        let g = crate::ghostty_backend::GhosttyScreen::new(
            cols,
            rows,
            crate::screen::DEFAULT_GHOSTTY_SCROLLBACK_BYTES,
            defaults,
        )
        .map_err(io::Error::other)?;
        Ok(Box::new(g))
    }
    #[cfg(not(feature = "ghostty"))]
    {
        let _ = defaults;
        let _ = (DEFAULT_CELL_WIDTH_PX, DEFAULT_CELL_HEIGHT_PX);
        Ok(Box::new(crate::screen::PlainAnsiScreen::new(
            cols,
            rows,
            max_scrollback,
        )))
    }
}
