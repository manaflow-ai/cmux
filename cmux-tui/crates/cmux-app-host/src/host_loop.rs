//! The app host process loop: read [`ToHost`] lines from fd 3, drive the VM,
//! write [`FromHost`] lines back. The only wait is a blocking read whose
//! timeout is the next app timer's due time (no polling: with no timer armed
//! the read blocks until the supervisor writes or closes the socket).

use std::io::{BufRead, BufReader, ErrorKind, Write};
use std::time::{Duration, Instant};

use crate::protocol::{FromHost, MAX_LINE_BYTES, ToHost};
use crate::vm::{AppVm, InitParams, Limits, VmError};

/// Exit codes of the host process.
pub mod exit {
    /// The supervisor closed fd 3 or sent `shutdown`.
    pub const OK: i32 = 0;
    /// A malformed or oversized line, or a message out of order.
    pub const PROTOCOL: i32 = 65;
    /// The VM hit a limit or the engine failed (a `fatal` line was sent first).
    pub const FATAL: i32 = 70;
    /// fd 3 could not be read or written.
    pub const IO: i32 = 74;
    /// The OS sandbox could not be applied.
    pub const SANDBOX: i32 = 77;
}

/// A connection the loop can read with a deadline.
pub trait Channel: std::io::Read {
    fn set_read_deadline(&self, timeout: Option<Duration>) -> std::io::Result<()>;
}

#[cfg(unix)]
impl Channel for std::os::unix::net::UnixStream {
    fn set_read_deadline(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        self.set_read_timeout(timeout.map(|t| t.max(Duration::from_millis(1))))
    }
}

/// Runs until the supervisor closes the channel, sends `shutdown`, or the VM dies, then drops
/// the VM (an engine a limit stopped is leaked: [`AppVm::engine_poisoned`]).
pub fn run<R: Channel, W: Write>(read: R, write: W, limits: Limits) -> i32 {
    let mut vm = None;
    serve(read, write, limits, &mut vm)
}

/// [`run`] for the host process: the VM is never freed, since the process exits next and the OS
/// takes the memory back. Freeing it is where an engine bug aborted the exit (cmuxterm-hq#15405).
pub fn run_then_exit<R: Channel, W: Write>(read: R, write: W, limits: Limits) -> i32 {
    let mut vm = None;
    let code = serve(read, write, limits, &mut vm);
    if let Some(vm) = vm {
        vm.leak();
    }
    code
}

const RETAINED_BUF_CAP: usize = 256 * 1024;
const INITIAL_BUF_CAP: usize = 4096;

/// The loop. The VM it creates stays in `vm` on every return, so the caller decides its end.
fn serve<R: Channel, W: Write>(
    read: R,
    mut write: W,
    limits: Limits,
    vm: &mut Option<AppVm>,
) -> i32 {
    let mut reader = BufReader::new(read);
    let mut line: Vec<u8> = Vec::with_capacity(INITIAL_BUF_CAP);
    let mut out_buf: Vec<u8> = Vec::with_capacity(INITIAL_BUF_CAP);
    // Track whether the socket currently has a read deadline (or has not yet been initialized)
    // so steady-state timerless loops skip redundant `setsockopt(SO_RCVTIMEO)` syscalls.
    let mut deadline_armed = true;
    loop {
        let timeout = vm
            .as_ref()
            .and_then(AppVm::next_timer_due)
            .map(|due| due.saturating_duration_since(Instant::now()));
        if timeout.is_some() || deadline_armed {
            if reader.get_ref().set_read_deadline(timeout).is_err() {
                return exit::IO;
            }
            deadline_armed = timeout.is_some();
        }
        match reader.read_until(b'\n', &mut line) {
            Ok(0) if line.is_empty() => return exit::OK,
            Ok(_) if line.last() == Some(&b'\n') => {}
            // End of input in the middle of a line.
            Ok(_) => return exit::PROTOCOL,
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                if line.len() > MAX_LINE_BYTES {
                    return exit::PROTOCOL;
                }
                if let Some(vm) = vm.as_mut() {
                    let fired = vm.fire_due_timers(Instant::now());
                    if let Some(code) = flush(vm, &mut write, &mut out_buf, fired) {
                        return code;
                    }
                }
                continue;
            }
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(_) => return exit::IO,
        }
        if line.len() > MAX_LINE_BYTES {
            return exit::PROTOCOL;
        }
        let message = match serde_json::from_slice::<ToHost>(&line) {
            Ok(message) => message,
            Err(_) => return exit::PROTOCOL,
        };
        line.clear();
        if line.capacity() > RETAINED_BUF_CAP {
            line.shrink_to(INITIAL_BUF_CAP);
        }
        match (vm.as_mut(), message) {
            (_, ToHost::Shutdown) => return exit::OK,
            (
                None,
                ToHost::Init {
                    app,
                    settings,
                    api_version,
                    ops,
                    known_ops,
                    locale,
                    strings,
                    main,
                    main_name,
                    state,
                },
            ) => {
                let created = match AppVm::new(limits) {
                    Ok(created) => vm.insert(created),
                    Err(error) => {
                        let _ = send(&mut write, &mut out_buf, &FromHost::InitFailed { error });
                        return exit::FATAL;
                    }
                };
                let outcome = created.init_with_state(
                    InitParams {
                        app,
                        settings,
                        api_version,
                        ops,
                        known_ops,
                        locale,
                        strings,
                        main,
                        main_name,
                    },
                    state,
                );
                let ready = match &outcome {
                    Ok(()) => Some(FromHost::Ready { runtime: runtime_version(created) }),
                    Err(VmError::Init(error)) => {
                        Some(FromHost::InitFailed { error: error.clone() })
                    }
                    Err(VmError::Fatal { .. }) => None,
                };
                let fatal = matches!(outcome, Err(VmError::Fatal { .. }));
                if let Some(code) =
                    flush(created, &mut write, &mut out_buf, if fatal { outcome } else { Ok(()) })
                {
                    return code;
                }
                if let Some(ready) = ready {
                    if send(&mut write, &mut out_buf, &ready).is_err() {
                        return exit::IO;
                    }
                    if matches!(ready, FromHost::InitFailed { .. }) {
                        return exit::FATAL;
                    }
                }
            }
            (None, _) | (Some(_), ToHost::Init { .. }) => return exit::PROTOCOL,
            (Some(vm), message) => {
                let outcome = handle(vm, message, &mut write, &mut out_buf);
                if let Some(code) = flush(vm, &mut write, &mut out_buf, outcome) {
                    return code;
                }
                // Steady supervisor traffic never lets the read time out, so
                // timers that came due meanwhile fire here. Skip the clock read
                // and flush pass entirely when no timers are armed.
                if vm.has_timers() {
                    let fired = vm.fire_due_timers(Instant::now());
                    if let Some(code) = flush(vm, &mut write, &mut out_buf, fired) {
                        return code;
                    }
                }
            }
        }
    }
}

fn handle<W: Write>(
    vm: &mut AppVm,
    message: ToHost,
    write: &mut W,
    out_buf: &mut Vec<u8>,
) -> Result<(), VmError> {
    match message {
        ToHost::Mount { mount, export, ctx } => {
            let error = vm.mount(&mount, &export, &ctx)?;
            // Scene ops of the first render go out before `mounted` in one batched write.
            let mut batch = vm.take_outbox();
            batch.push(FromHost::Mounted { mount, error });
            let _ = send_batch(write, out_buf, &batch);
            Ok(())
        }
        ToHost::Unmount { mount } => vm.unmount(&mount),
        ToHost::Dispatch { mount, node, event, payload } => {
            vm.dispatch(&mount, &node, &event, &payload)
        }
        ToHost::Tick { mount, now_ms } => vm.tick(&mount, now_ms),
        ToHost::Resolve { cb, ok, body } => vm.resolve(cb, ok, &body),
        ToHost::Event { sub, body } => vm.event(sub, &body),
        ToHost::Watch { watch, state } => vm.watch_state(watch, &state),
        ToHost::Settings { values } => vm.set_settings(&values),
        ToHost::Run { cb, export, args, gesture } => {
            vm.run_command(cb, &export, &args, gesture.as_deref())
        }
        ToHost::Init { .. } | ToHost::Shutdown => Ok(()),
    }
}

/// Writes the outbox; returns an exit code when the loop must end.
fn flush<W: Write>(
    vm: &mut AppVm,
    write: &mut W,
    out_buf: &mut Vec<u8>,
    outcome: Result<(), VmError>,
) -> Option<i32> {
    let outbox = vm.take_outbox();
    if !outbox.is_empty() && send_batch(write, out_buf, &outbox).is_err() {
        return Some(exit::IO);
    }
    match outcome {
        Err(VmError::Fatal { .. }) => Some(exit::FATAL),
        _ => None,
    }
}

fn runtime_version(vm: &mut AppVm) -> String {
    match vm.eval_json("globalThis.__cmuxAppRuntimeVersion") {
        Ok(Ok(serde_json::Value::String(version))) => version,
        _ => String::new(),
    }
}

fn encode_line(out_buf: &mut Vec<u8>, message: &FromHost) -> std::io::Result<()> {
    serde_json::to_writer(&mut *out_buf, message).map_err(std::io::Error::other)?;
    out_buf.push(b'\n');
    Ok(())
}

fn flush_buf<W: Write>(write: &mut W, out_buf: &mut Vec<u8>) -> std::io::Result<()> {
    let res = write.write_all(out_buf).and_then(|()| write.flush());
    out_buf.clear();
    if out_buf.capacity() > RETAINED_BUF_CAP {
        out_buf.shrink_to(INITIAL_BUF_CAP);
    }
    res
}

fn send<W: Write>(write: &mut W, out_buf: &mut Vec<u8>, message: &FromHost) -> std::io::Result<()> {
    out_buf.clear();
    encode_line(out_buf, message)?;
    flush_buf(write, out_buf)
}

fn send_batch<W: Write>(
    write: &mut W,
    out_buf: &mut Vec<u8>,
    messages: &[FromHost],
) -> std::io::Result<()> {
    out_buf.clear();
    for message in messages {
        encode_line(out_buf, message)?;
    }
    flush_buf(write, out_buf)
}
