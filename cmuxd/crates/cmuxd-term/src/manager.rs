use crate::pty::{PtyProcess, PtySpawnSpec};
use crate::screen::{DEFAULT_MAX_SCROLLBACK, PlainAnsiScreen, ScreenSnapshot, TerminalScreen};
use cmuxd_proto::TerminalId;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, VecDeque};
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use tokio::sync::broadcast;

/// Bounded raw byte output ring per terminal (256 KiB default) to protect daemon RSS.
pub const DEFAULT_BYTE_RING_CAP: usize = 256 * 1024;

/// Live chunk broadcast whenever a PTY emits output bytes.
#[derive(Debug, Clone)]
pub struct TerminalOutputChunk {
    pub terminal_id: TerminalId,
    pub seq: u64,
    pub bytes: Vec<u8>,
}

/// Summary metadata for a managed terminal session.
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
}

struct SessionInner {
    pty: Mutex<PtyProcess>,
    screen: Mutex<Box<dyn TerminalScreen>>,
    byte_ring: Mutex<VecDeque<u8>>,
    byte_ring_cap: usize,
    output_seq: AtomicU64,
    alive: AtomicBool,
    exit_code: Mutex<Option<i32>>,
    shutdown: AtomicBool,
}

struct ManagedTerminal {
    id: TerminalId,
    inner: Arc<SessionInner>,
    reader: Mutex<Option<JoinHandle<()>>>,
}

/// Concurrent manager owning live POSIX PTYs, screen state, and output broadcast channels.
pub struct TerminalManager {
    sessions: Mutex<BTreeMap<TerminalId, Arc<ManagedTerminal>>>,
    next_counter: AtomicU64,
    tx: broadcast::Sender<TerminalOutputChunk>,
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
        let (tx, _) = broadcast::channel(512);
        Self {
            sessions: Mutex::new(BTreeMap::new()),
            next_counter: AtomicU64::new(1),
            tx,
            max_scrollback: max_scrollback.max(32),
            byte_ring_cap: byte_ring_cap.max(4096),
        }
    }

    pub fn subscribe(&self) -> broadcast::Receiver<TerminalOutputChunk> {
        self.tx.subscribe()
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

        let pty = PtyProcess::spawn(&spec)?;
        let pid = pty.child_pid();
        let master_fd = pty.master_fd();
        let screen: Box<dyn TerminalScreen> =
            make_default_screen(spec.cols.max(1), spec.rows.max(1), self.max_scrollback);
        let backend = screen.backend_name().to_string();

        let inner = Arc::new(SessionInner {
            pty: Mutex::new(pty),
            screen: Mutex::new(screen),
            byte_ring: Mutex::new(VecDeque::with_capacity(self.byte_ring_cap.min(16_384))),
            byte_ring_cap: self.byte_ring_cap,
            output_seq: AtomicU64::new(0),
            alive: AtomicBool::new(true),
            exit_code: Mutex::new(None),
            shutdown: AtomicBool::new(false),
        });

        let reader_inner = Arc::clone(&inner);
        let reader_id = id.clone();
        let tx = self.tx.clone();
        let handle = std::thread::Builder::new()
            .name(format!("cmuxd-pty-{}", id))
            .spawn(move || pty_reader_loop(reader_id, master_fd, reader_inner, tx))?;

        let managed = Arc::new(ManagedTerminal {
            id: id.clone(),
            inner,
            reader: Mutex::new(Some(handle)),
        });

        self.sessions.lock().unwrap().insert(id.clone(), managed);

        Ok(TerminalInfo {
            terminal_id: id,
            pid,
            cols: spec.cols.max(1),
            rows: spec.rows.max(1),
            alive: true,
            exit_code: None,
            backend,
            output_seq: 0,
        })
    }

    pub fn write(&self, id: &TerminalId, bytes: &[u8]) -> io::Result<()> {
        let sess = self.get(id)?;
        sess.inner.pty.lock().unwrap().write_all(bytes)
    }

    pub fn resize(&self, id: &TerminalId, cols: u16, rows: u16) -> io::Result<()> {
        let sess = self.get(id)?;
        sess.inner.pty.lock().unwrap().resize(cols, rows)?;
        sess.inner.screen.lock().unwrap().resize(cols, rows);
        Ok(())
    }

    pub fn snapshot(&self, id: &TerminalId) -> io::Result<ScreenSnapshot> {
        let sess = self.get(id)?;
        let snap = sess.inner.screen.lock().unwrap().snapshot();
        Ok(snap)
    }

    pub fn read_tail_bytes(&self, id: &TerminalId, max_bytes: usize) -> io::Result<Vec<u8>> {
        let sess = self.get(id)?;
        let ring = sess.inner.byte_ring.lock().unwrap();
        let take = ring.len().min(max_bytes);
        let skip = ring.len() - take;
        Ok(ring.iter().skip(skip).copied().collect())
    }

    pub fn scrollback_tail(&self, id: &TerminalId, max_lines: usize) -> io::Result<Vec<String>> {
        let sess = self.get(id)?;
        let lines = sess.inner.screen.lock().unwrap().scrollback_tail(max_lines);
        Ok(lines)
    }

    pub fn info(&self, id: &TerminalId) -> io::Result<TerminalInfo> {
        let sess = self.get(id)?;
        Ok(session_info(&sess))
    }

    pub fn list(&self) -> Vec<TerminalInfo> {
        let map = self.sessions.lock().unwrap();
        map.values().map(|s| session_info(s)).collect()
    }

    pub fn close(&self, id: &TerminalId) -> io::Result<Option<i32>> {
        let sess = self
            .sessions
            .lock()
            .unwrap()
            .remove(id)
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, format!("terminal {id}")))?;
        sess.inner.shutdown.store(true, Ordering::SeqCst);
        let code = sess.inner.pty.lock().unwrap().terminate_and_reap();
        *sess.inner.exit_code.lock().unwrap() = code;
        sess.inner.alive.store(false, Ordering::SeqCst);
        if let Some(handle) = sess.reader.lock().unwrap().take() {
            let _ = handle.join();
        }
        Ok(code)
    }

    pub fn close_all(&self) {
        let ids: Vec<TerminalId> = self.sessions.lock().unwrap().keys().cloned().collect();
        for id in ids {
            let _ = self.close(&id);
        }
    }

    fn get(&self, id: &TerminalId) -> io::Result<Arc<ManagedTerminal>> {
        self.sessions
            .lock()
            .unwrap()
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

fn session_info(sess: &ManagedTerminal) -> TerminalInfo {
    let pid = sess.inner.pty.lock().unwrap().child_pid();
    let (cols, rows, backend) = {
        let scr = sess.inner.screen.lock().unwrap();
        (scr.cols(), scr.rows(), scr.backend_name().to_string())
    };
    TerminalInfo {
        terminal_id: sess.id.clone(),
        pid,
        cols,
        rows,
        alive: sess.inner.alive.load(Ordering::SeqCst),
        exit_code: *sess.inner.exit_code.lock().unwrap(),
        backend,
        output_seq: sess.inner.output_seq.load(Ordering::SeqCst),
    }
}

fn make_default_screen(cols: u16, rows: u16, max_scrollback: usize) -> Box<dyn TerminalScreen> {
    #[cfg(feature = "ghostty")]
    {
        if let Ok(g) = crate::ghostty_backend::GhosttyScreen::new(cols, rows, max_scrollback) {
            return Box::new(g);
        }
    }
    Box::new(PlainAnsiScreen::new(cols, rows, max_scrollback))
}

fn pty_reader_loop(
    terminal_id: TerminalId,
    master_fd: libc::c_int,
    inner: Arc<SessionInner>,
    tx: broadcast::Sender<TerminalOutputChunk>,
) {
    let mut buf = [0u8; 8192];
    loop {
        if inner.shutdown.load(Ordering::SeqCst) {
            break;
        }
        let mut pfd = libc::pollfd {
            fd: master_fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let ready = unsafe { libc::poll(&mut pfd, 1, 25) };
        if ready < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        if ready == 0 {
            if let Some(code) = inner.pty.lock().unwrap().try_wait() {
                *inner.exit_code.lock().unwrap() = Some(code);
                inner.alive.store(false, Ordering::SeqCst);
                break;
            }
            continue;
        }

        let n = unsafe { libc::read(master_fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len()) };
        if n > 0 {
            let chunk = buf[..n as usize].to_vec();
            {
                let mut scr = inner.screen.lock().unwrap();
                scr.feed(&chunk);
            }
            {
                let mut ring = inner.byte_ring.lock().unwrap();
                for &b in &chunk {
                    if ring.len() >= inner.byte_ring_cap {
                        ring.pop_front();
                    }
                    ring.push_back(b);
                }
            }
            let seq = inner.output_seq.fetch_add(1, Ordering::SeqCst) + 1;
            let _ = tx.send(TerminalOutputChunk {
                terminal_id: terminal_id.clone(),
                seq,
                bytes: chunk,
            });
        } else if n == 0 {
            break;
        } else {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::WouldBlock || err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            // Linux returns EIO on PTY master once slave side closes.
            break;
        }
    }

    if !inner.shutdown.load(Ordering::SeqCst)
        && let Some(code) = inner.pty.lock().unwrap().try_wait()
    {
        *inner.exit_code.lock().unwrap() = Some(code);
    }
    inner.alive.store(false, Ordering::SeqCst);
}
