//! A forwarded connection's splice across a carrier cut. The session host stops
//! reading the splice while the carrier is cut (the forward's tunnel window is
//! spent) and reads on when the tunnel resumes. Every byte of a body larger than
//! the window must arrive once and in order before the clean end; a host that
//! goes away during the cut must end the splice. Framed (`loopback-splice-v2`), a
//! target's reset must reach the host as a reset, never as the clean end.
//!
//! The host's end is an in-memory socket with a real socket's rules: one write
//! bound for all handles of the socket, a bounded buffer, and a write that fails
//! with `WouldBlock` once it waited for its bound. Its clock belongs to the test,
//! so a cut of one minute passes in one step, with no sleep. The daemon's side is
//! the real one: the line connection (which sets its 2 s write bound) hands the
//! socket to the splice, which connects a real TCP target.

use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpListener};
use std::sync::mpsc;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::mux::Mux;
use crate::platform::transport;
use crate::server::handle_connection;

/// The socket buffer from the daemon to the host.
const BUFFER: usize = 256 * 1024;
/// Larger than a tunnel stream's window (2 MiB), so the cut finds the window spent.
const BODY: usize = 8 * 1024 * 1024;
/// What the host reads before the cut.
const BEFORE_CUT: usize = 3 * 1024 * 1024;
/// Longer than any write bound of a line connection.
const CUT: Duration = Duration::from_secs(60);
/// A bound on each wait of the test, not a pause: each wait ends on its event first.
const WAIT: Duration = Duration::from_secs(30);
const RAW: &str = "loopback-splice";
const FRAMED: &str = "loopback-splice-v2";
/// The frame headers of `loopback-splice-v2`: the clean end and the abort.
const END: u32 = 0;
const RESET: u32 = u32::MAX;

/// How the daemon ended its framed half.
#[derive(Debug, PartialEq, Eq)]
enum Ending {
    End,
    Reset,
    /// The socket ended without an end frame.
    Closed,
}

#[derive(Default)]
struct State {
    to_daemon: VecDeque<u8>,
    /// The host shut down its writing half.
    host_finished: bool,
    /// The host closed its end.
    host_gone: bool,
    to_host: VecDeque<u8>,
    /// The daemon shut down its writing half.
    daemon_finished: bool,
    /// The daemon shut down its reading half.
    daemon_stopped_reading: bool,
    /// The socket's write bound (`SO_SNDTIMEO`): one for every handle.
    write_bound: Option<Duration>,
    /// The test's clock.
    now: Duration,
    /// When a daemon write began to wait for room in the buffer.
    waiting_since: Option<Duration>,
}

#[derive(Default)]
struct Pipe {
    state: Mutex<State>,
    changed: Condvar,
}

impl Pipe {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn wait<'a>(&self, state: MutexGuard<'a, State>) -> MutexGuard<'a, State> {
        self.changed.wait(state).unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Waits for `ready` within [`WAIT`]; `false` when the bound passed first.
    fn wait_until(&self, mut ready: impl FnMut(&State) -> bool) -> bool {
        let deadline = Instant::now() + WAIT;
        let mut state = self.lock();
        while !ready(&state) {
            let Some(left) = deadline.checked_duration_since(Instant::now()) else {
                return false;
            };
            state = self
                .changed
                .wait_timeout(state, left)
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .0;
        }
        true
    }

    fn update(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.lock());
        self.changed.notify_all();
    }
}

/// The daemon's end, as the line connection accepted it.
struct DaemonEnd(Arc<Pipe>);

impl Read for DaemonEnd {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let mut state = self.0.lock();
        loop {
            if !state.to_daemon.is_empty() {
                let count = buffer.len().min(state.to_daemon.len());
                for (slot, byte) in buffer.iter_mut().zip(state.to_daemon.drain(..count)) {
                    *slot = byte;
                }
                self.0.changed.notify_all();
                return Ok(count);
            }
            if state.host_finished || state.host_gone || state.daemon_stopped_reading {
                return Ok(0);
            }
            state = self.0.wait(state);
        }
    }
}

impl Write for DaemonEnd {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if bytes.is_empty() {
            return Ok(0);
        }
        let mut state = self.0.lock();
        loop {
            if state.host_gone || state.daemon_finished {
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            let room = BUFFER.saturating_sub(state.to_host.len());
            if room > 0 {
                let count = room.min(bytes.len());
                state.to_host.extend(&bytes[..count]);
                state.waiting_since = None;
                self.0.changed.notify_all();
                return Ok(count);
            }
            let now = state.now;
            let since = match state.waiting_since {
                Some(since) => since,
                None => {
                    state.waiting_since = Some(now);
                    self.0.changed.notify_all();
                    now
                }
            };
            if state.write_bound.is_some_and(|bound| now.saturating_sub(since) >= bound) {
                state.waiting_since = None;
                return Err(io::ErrorKind::WouldBlock.into());
            }
            state = self.0.wait(state);
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl transport::Stream for DaemonEnd {
    fn try_clone_box(&self) -> io::Result<Box<dyn transport::Stream>> {
        Ok(Box::new(Self(self.0.clone())))
    }

    /// Reads ignore their bound: the host always sends what the daemon waits for.
    fn set_read_timeout(&self, _timeout: Option<Duration>) -> io::Result<()> {
        Ok(())
    }

    fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.0.update(|state| state.write_bound = timeout);
        Ok(())
    }

    fn shutdown(&self, how: Shutdown) -> io::Result<()> {
        self.0.update(|state| {
            state.daemon_finished |= matches!(how, Shutdown::Write | Shutdown::Both);
            state.daemon_stopped_reading |= matches!(how, Shutdown::Read | Shutdown::Both);
        });
        Ok(())
    }
}

/// The session host's end.
struct Host(Arc<Pipe>);

impl Host {
    fn send(&self, bytes: &[u8]) {
        self.0.update(|state| state.to_daemon.extend(bytes));
    }

    fn finish(&self) {
        self.0.update(|state| state.host_finished = true);
    }

    fn go_away(&self) {
        self.0.update(|state| state.host_gone = true);
    }

    /// Up to `limit` bytes, fewer only at the daemon's end.
    fn read(&self, limit: usize) -> Vec<u8> {
        let mut read = Vec::with_capacity(limit.min(BODY));
        while read.len() < limit {
            let ready =
                self.0.wait_until(|state| !state.to_host.is_empty() || state.daemon_finished);
            assert!(ready, "the splice sent nothing within {WAIT:?}");
            let mut state = self.0.lock();
            if state.to_host.is_empty() {
                break;
            }
            let count = (limit - read.len()).min(state.to_host.len());
            read.extend(state.to_host.drain(..count));
            // There is room now: a writer that waited starts a new wait if it fills again.
            state.waiting_since = None;
            drop(state);
            self.0.changed.notify_all();
        }
        read
    }

    fn read_line(&self) -> Value {
        let mut line = Vec::new();
        while line.last() != Some(&b'\n') {
            let byte = self.read(1);
            assert!(!byte.is_empty(), "the splice ended before its answer");
            line.extend(byte);
        }
        serde_json::from_slice(&line).unwrap()
    }

    /// Framed data until `limit` bytes or the daemon's end of its half.
    fn read_frames(&self, limit: usize) -> (Vec<u8>, Option<Ending>) {
        let mut data = Vec::new();
        while data.len() < limit {
            let header = self.read(4);
            let Ok(header) = <[u8; 4]>::try_from(header.as_slice()) else {
                return (data, Some(Ending::Closed));
            };
            match u32::from_be_bytes(header) {
                END => return (data, Some(Ending::End)),
                RESET => return (data, Some(Ending::Reset)),
                length => {
                    let body = self.read(length as usize);
                    assert_eq!(body.len(), length as usize, "a frame ended early");
                    data.extend(body);
                }
            }
        }
        (data, None)
    }

    fn send_frame(&self, header: u32, body: &[u8]) {
        let mut frame = header.to_be_bytes().to_vec();
        frame.extend_from_slice(body);
        self.send(&frame);
    }

    /// The cut: the host reads nothing until a daemon write waits on a full buffer,
    /// then the clock passes `CUT`.
    fn cut(&self) {
        let waiting = self
            .0
            .wait_until(|state| state.waiting_since.is_some() && state.to_host.len() == BUFFER);
        assert!(waiting, "the target's bytes never filled the splice");
        self.0.update(|state| state.now += CUT);
    }
}

/// The byte at `index` of the body: each 4-byte word holds its own index, so a
/// lost, doubled or moved piece shows.
fn body_byte(index: usize) -> u8 {
    ((index / 4) as u32).to_le_bytes()[index % 4]
}

fn body() -> Vec<u8> {
    (0..BODY).map(body_byte).collect()
}

/// A target that sends the body and its end at once.
fn target() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let Ok((mut socket, _)) = listener.accept() else { return };
        if socket.write_all(&body()).is_ok() {
            let _ = socket.shutdown(Shutdown::Write);
        }
        // Holds the socket until the splice ends its upload.
        let _ = socket.read(&mut [0_u8; 1]);
    });
    port
}

/// A target that sends part of the body, then resets: it closes with the host's
/// byte unread, which sends a TCP reset instead of a FIN.
fn target_that_resets() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let Ok((mut socket, _)) = listener.accept() else { return };
        let _ = socket.write_all(&body()[..64 * 1024]);
        let _ = socket.peek(&mut [0_u8; 1]);
    });
    port
}

/// How the target's read of the upload ended: its bytes, and whether a reset ended it.
type Upload = (Vec<u8>, io::Result<()>);

/// A target that sends nothing and reads the upload to its end.
fn target_that_reads() -> (u16, mpsc::Receiver<Upload>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let (read, upload) = mpsc::channel();
    std::thread::spawn(move || {
        let Ok((mut socket, _)) = listener.accept() else { return };
        let mut received = Vec::new();
        let mut buffer = [0_u8; 4096];
        let ending = loop {
            match socket.read(&mut buffer) {
                Ok(0) => break Ok(()),
                Ok(count) => received.extend_from_slice(&buffer[..count]),
                Err(error) => break Err(error),
            }
        };
        let _ = read.send((received, ending));
    });
    (port, upload)
}

/// A line connection on the host's socket that sent the splice line `cmd` for the
/// target on `port` and got `ok`.
fn spliced(label: &str, cmd: &str, port: u16) -> (Host, mpsc::Receiver<()>) {
    let mux = Mux::new_for_test(label, crate::SurfaceOptions::default());
    let pipe = Arc::new(Pipe::default());
    let (ended, served) = mpsc::channel();
    let daemon_end = DaemonEnd(pipe.clone());
    std::thread::spawn(move || {
        handle_connection(mux, Box::new(daemon_end));
        let _ = ended.send(());
    });
    let host = Host(pipe);
    let line = json!({"id": 1, "cmd": cmd, "host": "127.0.0.1", "port": port, "stream": 1});
    host.send(format!("{line}\n").as_bytes());
    let answer = host.read_line();
    assert_eq!(answer["ok"], true, "{answer}");
    (host, served)
}

fn assert_whole_body(received: &[u8]) {
    assert_eq!(
        received.len(),
        BODY,
        "the splice ended cleanly with {} of {BODY} bytes after a cut of {CUT:?}",
        received.len()
    );
    let first_wrong =
        received.iter().enumerate().position(|(index, byte)| *byte != body_byte(index));
    assert_eq!(first_wrong, None, "the body differs from the target's at this byte");
}

#[test]
fn a_cut_in_the_middle_of_a_body_loses_no_byte_and_ends_only_after_the_last() {
    let (host, served) = spliced("splice-cut", RAW, target());
    let mut received = host.read(BEFORE_CUT);
    assert_eq!(received.len(), BEFORE_CUT, "the body ended before the cut");
    host.cut();
    // The tunnel resumed: the host reads on to the end.
    received.extend(host.read(BODY));
    assert_whole_body(&received);
    assert!(host.read(1).is_empty(), "bytes after the body's end");
    host.finish();
    served.recv_timeout(WAIT).expect("the splice did not end after both halves ended");
}

#[test]
fn a_cut_in_the_middle_of_a_framed_body_loses_no_byte_and_ends_with_its_end_frame() {
    let (host, served) = spliced("splice-cut-framed", FRAMED, target());
    let (mut received, ending) = host.read_frames(BEFORE_CUT);
    assert_eq!(ending, None, "the body ended before the cut");
    host.cut();
    let (rest, ending) = host.read_frames(usize::MAX);
    received.extend(rest);
    assert_whole_body(&received);
    assert_eq!(ending, Some(Ending::End), "the target's clean end did not come as its end frame");
    host.send_frame(END, &[]);
    served.recv_timeout(WAIT).expect("the splice did not end after both end frames");
}

#[test]
fn a_target_reset_reaches_the_host_as_a_reset_frame_never_as_the_end() {
    let (host, served) = spliced("splice-reset", FRAMED, target_that_resets());
    host.send_frame(1, b"x");
    let (_, ending) = host.read_frames(usize::MAX);
    assert_eq!(ending, Some(Ending::Reset), "the target's reset reached the host as {ending:?}");
    host.go_away();
    served.recv_timeout(WAIT).expect("the splice did not end after the reset");
}

#[test]
fn a_host_that_goes_away_during_a_cut_ends_the_splice() {
    let (host, served) = spliced("splice-gone", RAW, target());
    assert_eq!(host.read(BEFORE_CUT).len(), BEFORE_CUT);
    host.cut();
    host.go_away();
    served.recv_timeout(WAIT).expect("a write blocked on a gone host kept the splice alive");
}

#[test]
fn a_client_reset_in_the_middle_of_an_upload_resets_the_target_and_never_ends_the_reply() {
    let (port, upload) = target_that_reads();
    let (host, served) = spliced("splice-upload-reset", FRAMED, port);
    host.send_frame(5, b"hello");
    host.send_frame(RESET, &[]);
    let (received, ending) = upload.recv_timeout(WAIT).expect("the target's read never ended");
    assert_eq!(received, b"hello");
    assert!(
        ending.is_err(),
        "the client's reset reached the target as the clean end of a truncated upload"
    );
    // The reply's read ended because of the abort: that is a reset, not the target's end.
    let (_, ending) = host.read_frames(usize::MAX);
    assert_eq!(ending, Some(Ending::Reset), "the aborted reply reached the host as {ending:?}");
    host.go_away();
    served.recv_timeout(WAIT).expect("the splice did not end after the reset");
}
