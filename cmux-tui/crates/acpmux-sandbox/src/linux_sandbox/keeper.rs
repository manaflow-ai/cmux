//! Own the sandbox command and its host-side services in one process.
//!
//! Claude may be a daemon child or live in an agent host that survives daemon
//! restarts (including auto-updates). The proxy and notification supervisor
//! must live exactly as long as Claude: tying them to the daemon would lose
//! networking and could hang notified syscalls or undermine fail-closed handling.
//! A keeper owns the handoff socketpair, starts bwrap with unchanged standard
//! streams, and owns services until bwrap exits. SpawnPlan and both spawn paths
//! therefore need no additional descriptor plumbing.
//!
//! Linux remote chains require the bwrap probe and session canary to pass.
//! The supervisor enforces persistence write-opens, renames and creators.
//! Collection loops stop at finite input exhaustion.
//! Service loops stop on child exit, cancellation, or runtime teardown; the
//! supervisor thread stops on its eventfd or listener hangup.
pub use crate::linux_sandbox::loader_env_key;

use super::{bwrap, proxy, rules, supervisor};
use bwrap::Paths;
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::io::{self, Read};
use std::net::{Ipv4Addr, SocketAddr, TcpListener};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::net::UnixStream;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::thread::{self, JoinHandle};
use std::time::Duration;
use tokio::io::unix::AsyncFd;
use tokio::process::{Child, Command};
use tokio::signal::unix::{Signal, SignalKind, signal};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;
type Result<T> = std::result::Result<T, String>;

/// The supervisor stops when the sandbox child exits, the listener hangs up,
/// or keeper setup fails; dropping this guard signals its eventfd and joins it.
struct SupervisorHandle {
    stop: OwnedFd,
    join: Option<JoinHandle<io::Result<()>>>,
}
impl SupervisorHandle {
    fn start(notify: OwnedFd, policy: rules::WritePolicy) -> Result<Self> {
        let raw = unsafe { libc::eventfd(0, libc::EFD_CLOEXEC | libc::EFD_NONBLOCK) };
        if raw < 0 {
            return Err(format!("create supervisor stop eventfd: {}", io::Error::last_os_error()));
        }
        // SAFETY: eventfd returned a new owned descriptor.
        let stop = unsafe { OwnedFd::from_raw_fd(raw) };
        let thread_stop =
            stop.try_clone().map_err(|e| format!("clone supervisor stop eventfd: {e}"))?;
        let join = thread::Builder::new()
            .name("acpmux-sandbox-supervisor".into())
            .spawn(move || supervisor::run(notify, policy, thread_stop))
            .map_err(|e| format!("start sandbox supervisor: {e}"))?;
        Ok(Self { stop, join: Some(join) })
    }

    fn signal(&self) -> Result<()> {
        let one = 1u64;
        let size = size_of::<u64>();
        // SAFETY: stop is an eventfd and the pointer references one u64.
        let written =
            unsafe { libc::write(self.stop.as_raw_fd(), (&one as *const u64).cast(), size as _) };
        if usize::try_from(written).ok() == Some(size)
            || (written < 0 && io::Error::last_os_error().kind() == io::ErrorKind::WouldBlock)
        {
            Ok(())
        } else {
            Err(format!("stop sandbox supervisor: {}", io::Error::last_os_error()))
        }
    }

    fn stop_join(mut self) -> Result<()> {
        self.signal()?;
        let join = self.join.take().ok_or("sandbox supervisor already joined")?;
        join.join()
            .map_err(|_| "sandbox supervisor thread panicked".to_owned())?
            .map_err(|e| format!("sandbox supervisor: {e}"))
    }
}
impl Drop for SupervisorHandle {
    fn drop(&mut self) {
        let _ = self.signal();
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
    }
}
/// Hidden canary helper; the parent's 20-second canary deadline bounds connect.
/// Only an explicit permission denial proves the Unix-socket boundary held.
pub fn canary_unix(args: &[OsString]) -> Result<()> {
    let [path] = args else {
        return Err("expected one Unix socket path".into());
    };
    match UnixStream::connect(path) {
        Ok(_) => println!("unix=0"),
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => println!("unix=1"),
        Err(e) => return Err(format!("Unix canary could not run: {e}")),
    }
    Ok(())
}

/// Hidden canary helper; rename(2) runs exactly once for the supplied pair.
/// It reports only the two supervisor denial errnos; all other errors refuse.
pub fn canary_rename(args: &[OsString]) -> Result<()> {
    let [source, destination] = args else {
        return Err("expected source and destination paths".into());
    };
    let source =
        std::ffi::CString::new(source.as_encoded_bytes()).map_err(|_| "source contains NUL")?;
    let destination = std::ffi::CString::new(destination.as_encoded_bytes())
        .map_err(|_| "destination contains NUL")?;
    // SAFETY: both strings are NUL-terminated and remain live for the call.
    if unsafe { libc::rename(source.as_ptr(), destination.as_ptr()) } == 0 {
        println!("rename=0");
        return Ok(());
    }
    let error = io::Error::last_os_error();
    match error.raw_os_error() {
        Some(libc::EPERM | libc::EACCES) => {
            println!("rename=1");
            Ok(())
        }
        _ => Err(format!("canary rename: {error}")),
    }
}

#[derive(Debug)]
struct Options {
    paths: Paths,
    proxy_port: u16,
    api: Option<SocketAddr>,
    /// Claude's API port on another host (`--api-remote-port`): the proxy
    /// lets that port through to non-loopback addresses, as Seatbelt does on
    /// macOS. No listener is made for it.
    api_remote: Option<u16>,
    program: String,
    args: Vec<String>,
}
fn absolute(value: &str) -> Result<PathBuf> {
    let path = PathBuf::from(value);
    if !path.is_absolute() || path.components().any(|c| c == std::path::Component::ParentDir) {
        return Err(format!("expected absolute path without ..: {value:?}"));
    }
    Ok(path)
}
/// Argument iteration ends at --, exhausted input, or the first invalid option.
fn parse(args: Vec<OsString>) -> Result<Options> {
    let args = args
        .into_iter()
        .map(|s| s.into_string().map_err(|_| "arguments must be UTF-8"))
        .collect::<std::result::Result<Vec<_>, _>>()?;
    if args.iter().any(|s| s.contains('\0')) {
        return Err("argument contains NUL".into());
    }
    let end = args.iter().position(|s| s == "--").ok_or("missing --")?;
    let mut values = BTreeMap::new();
    let mut input = args.get(..end).unwrap_or_default().iter();
    while let Some(flag) = input.next() {
        let value = match flag.as_str() {
            "--api-loopback-v4" | "--api-loopback-v6" => "",
            "--cwd"
            | "--tmpdir"
            | "--home"
            | "--claude-tmp-project"
            | "--claude-project"
            | "--proxy-port"
            | "--api-port"
            | "--api-remote-port" => {
                input.next().ok_or_else(|| format!("missing value for {flag}"))?
            }
            _ => return Err(format!("unknown option: {flag}")),
        };
        if values.insert(flag.as_str(), value).is_some() {
            return Err(format!("duplicate {flag}"));
        }
    }
    let required = |key| values.get(key).copied().ok_or_else(|| format!("missing {key}"));
    let port = |value: &str| -> Result<u16> {
        if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
            return Err("invalid port".into());
        }
        value.parse::<u16>().ok().filter(|p| *p != 0).ok_or_else(|| "invalid port".into())
    };
    let proxy_port = port(required("--proxy-port")?)?;
    let api_port = values.get("--api-port").map(|v| port(v)).transpose()?;
    let v4 = values.contains_key("--api-loopback-v4");
    let v6 = values.contains_key("--api-loopback-v6");
    if v6 {
        return Err(
            "IPv6 API loopback is unavailable until the init handshake carries its family".into()
        );
    }
    if (v4 && v6) || api_port.is_some() != (v4 || v6) || api_port == Some(proxy_port) {
        return Err("API needs one loopback family and a port distinct from the proxy".into());
    }
    let api_remote = values.get("--api-remote-port").map(|v| port(v)).transpose()?;
    if api_remote.is_some() && (api_port.is_some() || api_remote == Some(proxy_port)) {
        return Err(
            "a remote API port excludes a loopback one and must differ from the proxy".into()
        );
    }
    let program = args.get(end.saturating_add(1)).ok_or("missing program after --")?;
    absolute(program)?;
    Ok(Options {
        paths: Paths {
            cwd: absolute(required("--cwd")?)?,
            tmp: absolute(required("--tmpdir")?)?,
            home: absolute(required("--home")?)?,
            claude_tmp_project: absolute(required("--claude-tmp-project")?)?,
            claude_project: absolute(required("--claude-project")?)?,
        },
        proxy_port,
        api: api_port.map(|p| SocketAddr::new(Ipv4Addr::LOCALHOST.into(), p)),
        api_remote,
        program: program.clone(),
        args: args.get(end.saturating_add(2)..).unwrap_or_default().to_vec(),
    })
}
fn validate_handoff_with_notify(
    payload: &[u8],
    mut fds: Vec<OwnedFd>,
    proxy_port: u16,
    api_port: Option<u16>,
) -> Result<(Vec<TcpListener>, OwnedFd)> {
    let expected = 1usize.saturating_add(usize::from(api_port.is_some()));
    if fds.len() != expected.saturating_add(1) {
        return Err("handoff missing supervisor notification fd".into());
    }
    let notify = fds.pop().ok_or("handoff missing supervisor notification fd")?;
    let listeners = validate_handoff_inner(payload, fds, proxy_port, api_port, true)?;
    validate_notify_fd(notify.as_raw_fd())?;
    Ok((listeners, notify))
}

fn validate_notify_fd(_fd: RawFd) -> Result<()> {
    let mut id = 0u64;
    let request = libc::SECCOMP_IOCTL_NOTIF_ID_VALID as _;
    // SAFETY: the request reads the initialized notification id only.
    let result = unsafe { libc::ioctl(_fd, request, &mut id) };
    if result == 0 {
        return Err("handoff fd is not a seccomp listener (notification id accepted)".into());
    }
    let error = io::Error::last_os_error();
    if error.raw_os_error() != Some(libc::ENOENT) {
        return Err(format!("handoff fd is not a seccomp listener: {error}"));
    }
    let target = std::fs::read_link(format!("/proc/self/fd/{_fd}"))
        .map_err(|e| format!("handoff fd is not a seccomp listener: {e}"))?;
    if target != Path::new("anon_inode:seccomp notify") {
        return Err("handoff fd is not a seccomp listener (wrong inode type)".into());
    }
    Ok(())
}

fn validate_handoff_inner(
    payload: &[u8],
    fds: Vec<OwnedFd>,
    proxy_port: u16,
    api_port: Option<u16>,
    prove_namespace: bool,
) -> Result<Vec<TcpListener>> {
    #[derive(serde::Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Ports {
        proxy: u16,
        api: serde_json::Value,
    }
    let ports: Ports = serde_json::from_slice(payload).map_err(|e| format!("handoff JSON: {e}"))?;
    if ports.proxy != proxy_port
        || ports.api != serde_json::json!(api_port)
        || fds.len() != 1usize.saturating_add(usize::from(api_port.is_some()))
        || proxy_port == 0
    {
        return Err("handoff descriptor count or JSON ports mismatch".into());
    }
    fds.into_iter()
        .zip(std::iter::once(proxy_port).chain(api_port))
        .map(|(fd, port)| {
            for (option, expected) in [
                (libc::SO_TYPE, libc::SOCK_STREAM),
                (libc::SO_ACCEPTCONN, 1),
                (libc::SO_PROTOCOL, libc::IPPROTO_TCP),
            ] {
                let mut value: libc::c_int = 0;
                let mut len = libc::socklen_t::try_from(size_of_val(&value)).unwrap_or(0);
                let raw = fd.as_raw_fd();
                let output = (&mut value as *mut libc::c_int).cast();
                // SAFETY: fd is live and the correctly sized output buffers are writable.
                if unsafe { libc::getsockopt(raw, libc::SOL_SOCKET, option, output, &mut len) } != 0
                    || value != expected
                {
                    return Err("handoff fd is not a listening TCP socket".into());
                }
            }
            if prove_namespace && listener_in_keeper_namespace(fd.as_raw_fd())? {
                return Err("handoff listener is in the keeper network namespace".into());
            }
            let listener = TcpListener::from(fd);
            if listener.local_addr().map_err(|e| e.to_string())?
                != SocketAddr::from((Ipv4Addr::LOCALHOST, port))
            {
                return Err("handoff listener address mismatch".into());
            }
            listener.set_nonblocking(true).map_err(|e| e.to_string())?;
            Ok(listener)
        })
        .collect()
}
#[cfg(test)]
fn validate_handoff_for_test(
    payload: &[u8],
    fds: Vec<OwnedFd>,
    proxy_port: u16,
    api_port: Option<u16>,
) -> Result<Vec<TcpListener>> {
    validate_handoff_inner(payload, fds, proxy_port, api_port, false)
}
const SIOCGSKNS: libc::c_ulong = 0x894c;
fn stat_fd(fd: RawFd) -> Result<(u64, u64)> {
    // SAFETY: `stat` is an initialized output buffer and fd is owned by caller.
    let mut stat = unsafe { std::mem::zeroed::<libc::stat>() };
    if unsafe { libc::fstat(fd, &mut stat) } != 0 {
        return Err(io::Error::last_os_error().to_string());
    }
    // st_dev and st_ino are u64 on 64-bit Linux, not on every libc target.
    #[allow(clippy::unnecessary_cast)]
    let ids = (stat.st_dev as u64, stat.st_ino as u64);
    Ok(ids)
}
fn listener_in_keeper_namespace(fd: RawFd) -> Result<bool> {
    // SAFETY: fd is a live socket; SIOCGSKNS returns a descriptor, not an output buffer.
    let netns = unsafe { libc::ioctl(fd, SIOCGSKNS as _, 0) };
    if netns < 0 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(libc::EPERM) {
            return Err(
                "handoff listener is not in the sandbox network namespace (SIOCGSKNS: EPERM)"
                    .into(),
            );
        }
        return Err(error.to_string());
    }
    // SAFETY: successful SIOCGSKNS returns a new owned descriptor.
    let netns = unsafe { OwnedFd::from_raw_fd(netns) };
    let current = std::fs::File::open("/proc/self/ns/net").map_err(|e| e.to_string())?;
    Ok(stat_fd(netns.as_raw_fd())? == stat_fd(current.as_raw_fd())?)
}
/// Ancillary traversal stops at the kernel-provided buffer end. Every received
/// descriptor is owned before any truncation/error return, so rejection closes it.
fn recv_chunk(fd: RawFd, bytes: &mut [u8]) -> io::Result<(usize, Vec<OwnedFd>)> {
    let mut control = [0usize; 8];
    let mut iov = libc::iovec { iov_base: bytes.as_mut_ptr().cast(), iov_len: bytes.len() as _ };
    // SAFETY: message, iovec and aligned ancillary storage remain live throughout
    // recvmsg and traversal; SCM_RIGHTS supplies new descriptors owned only here.
    unsafe {
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1 as _;
        msg.msg_control = control.as_mut_ptr().cast();
        msg.msg_controllen = size_of_val(&control) as _;
        let n = libc::recvmsg(fd, &mut msg, libc::MSG_CMSG_CLOEXEC | libc::MSG_DONTWAIT);
        if n < 0 {
            return Err(io::Error::last_os_error());
        }
        let mut fds = Vec::new();
        let mut unexpected = false;
        let mut header = libc::CMSG_FIRSTHDR(&msg);
        while !header.is_null() {
            if (*header).cmsg_level == libc::SOL_SOCKET && (*header).cmsg_type == libc::SCM_RIGHTS {
                let cmsg_len = (*header).cmsg_len;
                let length: usize = cmsg_len as _;
                if length < libc::CMSG_LEN(0) as usize {
                    return Err(io::Error::other("invalid handoff control length"));
                }
                let count = length
                    .saturating_sub(libc::CMSG_LEN(0) as usize)
                    .checked_div(size_of::<RawFd>())
                    .unwrap_or(0);
                for index in 0..count {
                    fds.push(OwnedFd::from_raw_fd(std::ptr::read_unaligned(
                        libc::CMSG_DATA(header).cast::<RawFd>().add(index),
                    )));
                }
            } else {
                unexpected = true;
            }
            header = libc::CMSG_NXTHDR(&msg, header);
        }
        if unexpected || msg.msg_flags & (libc::MSG_CTRUNC | libc::MSG_TRUNC) != 0 {
            return Err(io::Error::other("unexpected or truncated handoff control data"));
        }
        Ok((usize::try_from(n).map_err(|_| io::Error::other("negative recvmsg"))?, fds))
    }
}
/// Stops at newline, EOF/error, 1024 bytes or excess descriptors. The caller's
/// twenty-second deadline and child/signal handling bound readiness waits.
async fn handoff(socket: &AsyncFd<UnixStream>) -> Result<(Vec<u8>, Vec<OwnedFd>)> {
    let mut bytes = Vec::new();
    let mut fds = Vec::new();
    while bytes.len() < 1024 {
        let mut chunk = [0u8; 1024];
        let mut ready = socket.readable().await.map_err(|e| e.to_string())?;
        let result = ready.try_io(|s| {
            recv_chunk(
                s.as_raw_fd(),
                chunk.get_mut(..1024usize.saturating_sub(bytes.len())).unwrap_or_default(),
            )
        });
        let (n, received) = match result {
            Err(_) => continue,
            Ok(result) => result.map_err(|e| e.to_string())?,
        };
        fds.extend(received);
        if n == 0 || fds.len() > 3 {
            return Err("handoff EOF or excess descriptors".into());
        }
        bytes.extend_from_slice(chunk.get(..n).unwrap_or_default());
        if bytes.contains(&b'\n') {
            return Ok((bytes, fds));
        }
    }
    Err("oversized handoff JSON".into())
}
fn exit_code(status: ExitStatus) -> i32 {
    status.code().unwrap_or_else(|| 128i32.saturating_add(status.signal().unwrap_or(libc::SIGKILL)))
}
fn secure_ancestors(path: &Path) -> Result<()> {
    for ancestor in path.ancestors() {
        let metadata = std::fs::symlink_metadata(ancestor).map_err(|e| e.to_string())?;
        if metadata.uid() != 0 || metadata.mode() & 0o022 != 0 {
            return Err(format!("untrusted bwrap ancestor: {}", ancestor.display()));
        }
    }
    Ok(())
}
fn open_bwrap() -> Result<OwnedFd> {
    let path = PathBuf::from("/usr/bin/bwrap");
    secure_ancestors(&path)?;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_PATH | libc::O_CLOEXEC | libc::O_NOFOLLOW)
        .open(&path)
        .map_err(|e| format!("open /usr/bin/bwrap: {e}"))?;
    let fd: OwnedFd = file.into();
    let (dev, ino) = stat_fd(fd.as_raw_fd())?;
    let metadata = file_metadata(fd.as_raw_fd())?;
    if metadata.uid() != 0
        || metadata.mode() & 0o022 != 0
        || metadata.mode() & libc::S_IFMT != libc::S_IFREG
        || dev == 0
        || ino == 0
    {
        return Err("/usr/bin/bwrap is not a root-owned non-writable regular file".into());
    }
    Ok(fd)
}
fn file_metadata(fd: RawFd) -> Result<std::fs::Metadata> {
    let proc = format!("/proc/self/fd/{fd}");
    std::fs::metadata(proc).map_err(|e| e.to_string())
}
/// Open the host executable once. The fd is mounted read-only inside bwrap,
/// so replacing its pathname cannot change the init inode after this check.
fn executable(denies: &[PathBuf], writable: &[PathBuf]) -> Result<(OwnedFd, PathBuf)> {
    let exe = std::env::current_exe().and_then(std::fs::canonicalize).map_err(|e| e.to_string())?;
    if exe.to_str().is_none()
        || denies.iter().chain(writable).any(|p| exe.starts_with(p))
        || exe.starts_with("/dev")
        || exe.starts_with("/proc")
    {
        return Err("keeper executable is masked or not UTF-8".into());
    }
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_CLOEXEC | libc::O_NOFOLLOW)
        .open(&exe)
        .map_err(|e| e.to_string())?;
    let fd: OwnedFd = file.into();
    if !file_metadata(fd.as_raw_fd())?.is_file() {
        return Err("keeper executable is not a readable regular file".into());
    }
    Ok((fd, exe))
}
// Pin before any wait/reap; the descriptor cannot target a recycled PID.
fn open_pidfd(pid: u32) -> io::Result<OwnedFd> {
    let pid_t =
        libc::pid_t::try_from(pid).map_err(|_| io::Error::from_raw_os_error(libc::EINVAL))?;
    let fd = unsafe { libc::syscall(libc::SYS_pidfd_open, pid_t, 0 as libc::c_uint) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: a successful pidfd_open returns a new owned descriptor.
    let raw_fd = RawFd::try_from(fd).map_err(|_| io::Error::from_raw_os_error(libc::EMFILE))?;
    Ok(unsafe { OwnedFd::from_raw_fd(raw_fd) })
}
fn signal_pidfd(fd: RawFd, number: libc::c_int) -> io::Result<()> {
    // SAFETY: null siginfo requests the kernel-generated signal information.
    let result = unsafe {
        libc::syscall(
            libc::SYS_pidfd_send_signal,
            fd,
            number,
            std::ptr::null::<libc::siginfo_t>(),
            0 as libc::c_uint,
        )
    };
    if result < 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
}
/// Stops on the child-exit cancellation token, closed signal stream, or
/// forwarding error. The owned pidfd only ever addresses the original child.
/// Hands the streams back with whether it forwarded a signal, so a second try
/// ([`run`]) misses none and never follows a request to stop.
async fn forward_signals(
    pidfd: OwnedFd,
    signals: [Signal; 3],
    stop: CancellationToken,
) -> Result<([Signal; 3], bool)> {
    let [mut term, mut int, mut hup] = signals;
    let mut forwarded = false;
    loop {
        let (received, number) = tokio::select! {
            biased;
            _ = stop.cancelled() => return Ok(([term, int, hup], forwarded)),
            v = term.recv() => (v, libc::SIGTERM),
            v = int.recv() => (v, libc::SIGINT),
            v = hup.recv() => (v, libc::SIGHUP),
        };
        if received.is_none() {
            return Err("signal stream closed".into());
        }
        forwarded = true;
        if let Err(error) = signal_pidfd(pidfd.as_raw_fd(), number)
            && error.raw_os_error() != Some(libc::ESRCH)
        {
            return Err(error.to_string());
        }
    }
}
/// Poll through synchronous listener setup before ack. The pending service is
/// then owned by the JoinSet and stops on cancellation or runtime teardown.
async fn start_service(
    services: &mut JoinSet<io::Result<()>>,
    future: impl Future<Output = io::Result<()>> + Send + 'static,
) -> Result<()> {
    let mut future = Box::pin(future);
    let startup = std::future::poll_fn(|cx| std::task::Poll::Ready(future.as_mut().poll(cx))).await;
    match startup {
        std::task::Poll::Pending => {}
        std::task::Poll::Ready(result) => {
            return Err(format!("sandbox service failed during startup: {result:?}"));
        }
    }
    services.spawn(future);
    Ok(())
}
/// Handoff ends within 20 s or on child exit. Services stop on child exit,
/// accept failure, cancellation or future drop; JoinSet drop aborts all tunnels.
///
/// `pinned` (the plan's descriptors) is dropped right before the ack: while it is still there the
/// sandboxed program cannot have run, so the caller may try again.
async fn session(
    child: &mut Child,
    socket: UnixStream,
    options: &Options,
    policy: rules::WritePolicy,
    relay_stop: CancellationToken,
    pinned: &mut Option<Vec<OwnedFd>>,
) -> Result<i32> {
    socket.set_nonblocking(true).map_err(|e| e.to_string())?;
    // SAFETY: `socket` is an owned `UnixStream` whose descriptor stays valid for the lifetime of `AsyncFd`.
    let socket = unsafe { AsyncFd::register(socket) }.map_err(|e| e.to_string())?;
    let (payload, fds) = tokio::select! {
        status = child.wait() => {
            relay_stop.cancel();
            return Err(format!("bwrap exited before handoff: {status:?}"));
        },
        result = tokio::time::timeout(Duration::from_secs(20), handoff(&socket)) => result.map_err(|_| "handoff timed out after 20 s")??,
    };
    // G1b SUPERVISOR HOOK: the init helper sends listeners followed by the
    // notify fd. The supervisor owns it before ack, so no target can exec
    // without a host receiver for every notified write-open.
    let (listeners, notify) = validate_handoff_with_notify(
        &payload,
        fds,
        options.proxy_port,
        options.api.map(|a| a.port()),
    )?;
    let mut listeners = listeners.into_iter();
    let supervisor = SupervisorHandle::start(notify, policy)?;
    let stop = CancellationToken::new();
    let mut services = JoinSet::new();
    let policy = net_policy(options);
    start_service(
        &mut services,
        proxy::serve_proxy(listeners.next().ok_or("missing proxy listener")?, policy, stop.clone()),
    )
    .await?;
    if let Some(target) = options.api {
        start_service(
            &mut services,
            proxy::serve_forward(
                listeners.next().ok_or("missing API listener")?,
                target,
                stop.clone(),
            ),
        )
        .await?;
    }
    let fd = socket.as_raw_fd();
    let flags = libc::MSG_NOSIGNAL | libc::MSG_DONTWAIT;
    *pinned = None;
    // SAFETY: live socket and one readable byte; never block or raise SIGPIPE.
    if unsafe { libc::send(fd, b"1".as_ptr().cast(), 1, flags) } != 1 {
        return Err(format!("handoff ack: {}", io::Error::last_os_error()));
    }
    drop(socket);
    let result = tokio::select! {
        status = child.wait() => {
            relay_stop.cancel();
            status.map(exit_code).map_err(|e| e.to_string())
        },
        service = services.join_next() => Err(format!("sandbox service ended: {service:?}")),
    };
    stop.cancel();
    // Cancellation stops proxy and forward loops; shutdown awaits every task
    // before the supervisor eventfd is joined and the keeper exits.
    services.shutdown().await;
    let supervisor_result = supervisor.stop_join();
    match (result, supervisor_result) {
        (Err(error), _) => Err(error),
        (Ok(code), Ok(_)) => Ok(code),
        (Ok(_), Err(error)) => Err(error),
    }
}

/// The proxy's port policy: the loopback API port (served by the forwarder),
/// else a remote API port, else 80/443 only.
fn net_policy(options: &Options) -> proxy::NetPolicy {
    proxy::NetPolicy {
        api: options.api.map(|a| (a.port(), true)).or(options.api_remote.map(|p| (p, false))),
    }
}

fn init_prefix(
    exe: &Path,
    daemon_prefix: Vec<OsString>,
    handoff_fd: RawFd,
    proxy_port: u16,
    api: Option<SocketAddr>,
) -> Result<Vec<String>> {
    let mut prefix = vec![exe.to_str().ok_or("non-UTF-8 executable")?.to_owned()];
    prefix.extend(
        daemon_prefix
            .into_iter()
            .map(|s| s.into_string().map_err(|_| "non-UTF-8 invocation prefix"))
            .collect::<std::result::Result<Vec<_>, _>>()?,
    );
    prefix.extend([
        "__remote-sandbox-init".into(),
        "--handoff-fd".into(),
        handoff_fd.to_string(),
        "--proxy-port".into(),
        proxy_port.to_string(),
    ]);
    if let Some(api) = api {
        prefix.extend(["--api-port".into(), api.port().to_string()]);
    }
    prefix.push("--".into());
    Ok(prefix)
}

/// The remote chain's parsed write policy and its full read-deny list for
/// `paths`. The keeper's plan and the hub's canary alias probe both use it, so
/// the probe looks up exactly the names the plan hides.
pub fn remote_policy(paths: &Paths) -> Result<(rules::WritePolicy, Vec<PathBuf>)> {
    let params = [
        ("CWD", &paths.cwd),
        ("TMPDIR", &paths.tmp),
        ("HOME", &paths.home),
        ("CLAUDE_TMP_PROJECT", &paths.claude_tmp_project),
        ("CLAUDE_PROJECT", &paths.claude_project),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_owned(), v.clone()))
    .collect();
    let policy = rules::WritePolicy::from_profile(crate::remote_chain_profile::PROFILE, &params)
        .map_err(|e| e.to_string())?;
    let mut denies = policy.read_denies();
    denies.extend(bwrap::LINUX_READ_DENIES.iter().map(|p| paths.home.join(p)));
    Ok((policy, denies))
}

/// The canary's alias probe for a remote chain bound to `paths`.
pub fn remote_alias_probe(paths: &Paths) -> Result<bwrap::AliasProbe> {
    let (_, denies) = remote_policy(paths)?;
    bwrap::alias_probe(paths, &denies)
}

/// Setup collections are finite. Signal relay ends with session; on failure,
/// SIGKILL/reaping has a five-second deadline and kill_on_drop is a final backstop.
///
/// The plan pins every file and folder of the HOME by descriptor, and bwrap mounts them a moment
/// later. A program that replaces one in between (Claude Code rewrites `~/.claude.json` by rename)
/// leaves a descriptor with no path, and bwrap stops with "Can't find source path
/// /proc/self/fd/N". Nothing ran yet then ([`session`] `pinned`), so the keeper plans again from
/// the HOME as it is now, up to [`TRIES`] times. Any other failure, one after the program could
/// start, and one after a signal to stop are final, as before.
async fn run(options: Options) -> Result<i32> {
    let signals = [
        signal(SignalKind::terminate()).map_err(|e| e.to_string())?,
        signal(SignalKind::interrupt()).map_err(|e| e.to_string())?,
        signal(SignalKind::hangup()).map_err(|e| e.to_string())?,
    ];
    tries(TRY_FOR, signals, async |signals| attempt(&options, signals).await).await
}

/// Runs `attempt` until it ends for good, [`TRIES`] times or for `at_most`; it hands back what the
/// next one needs only when another try can help. Its last error is [`KEPT_CHANGING`].
async fn tries<S>(
    at_most: Duration,
    mut state: S,
    mut attempt: impl AsyncFnMut(S) -> (Result<i32>, Option<(&'static str, S)>),
) -> Result<i32> {
    let started = tokio::time::Instant::now();
    let mut n = 1;
    loop {
        let (result, again) = attempt(state).await;
        let (error, (kind, back)) = match (result, again) {
            (Err(error), Some(again)) => (error, again),
            (result, _) => return result,
        };
        if n == TRIES || started.elapsed() >= at_most {
            eprintln!("remote sandbox keeper: gave up: kind={kind} tries={n}: {error}");
            return Err(KEPT_CHANGING.into());
        }
        eprintln!("remote sandbox keeper: {REPLACED}{kind} try={n}");
        state = back;
        n = n.saturating_add(1);
    }
}

/// What the person reads when [`run`] gave up; the line before it has the details.
pub const KEPT_CHANGING: &str =
    "This chat could not start because files in the home folder kept changing; try again.";

/// How often [`run`] plans the sandbox before it gives up.
const TRIES: u32 = 5;
/// No try starts later than this after the first one. A try takes some 20 ms; one that hangs ends
/// after the 20 s of [`session`]'s handoff and is then the last.
const TRY_FOR: Duration = Duration::from_secs(5);
/// How a plan's error starts when a file of the HOME came, went or was replaced while it was read.
/// Only these: a changed folder on the way to a denied file, a denied file that now resolves
/// elsewhere, and every other refusal end the start.
const CHANGED: [&str; 7] = [
    "HOME child changed",
    "cannot stat HOME child",
    "cannot snapshot",
    "cannot read symlink",
    "bind source changed",
    "cannot canonicalize bind source",
    "cannot open bind source",
];
fn changed_while_planning(error: &str) -> bool {
    CHANGED.iter().any(|says| error.starts_with(says))
}

/// The line [`run`] writes to stderr before another try, followed by the kind of the replaced
/// source ([`source_kind`]): a fixed word, never a name.
pub const REPLACED: &str = "pinned source replaced before start: kind=";

/// The kind of the first of `fds` that has no path any more or another one, by where `argv`
/// mounts it. None: every one still has its path.
fn replaced_source(argv: &[String], fds: &[OwnedFd], paths: &Paths) -> Option<&'static str> {
    let mounts: Vec<(&str, &Path)> = argv
        .windows(3)
        .filter_map(|w| match w {
            [flag, n, at] if flag.ends_with("bind-fd") => Some((n.as_str(), Path::new(at))),
            _ => None,
        })
        .collect();
    fds.iter().find_map(|fd| {
        let link = std::fs::read_link(format!("/proc/self/fd/{}", fd.as_raw_fd())).ok()?;
        let number = fd.as_raw_fd().to_string();
        let at = mounts.iter().find(|(n, _)| *n == number).map(|(_, at)| at.to_path_buf());
        let deleted = link.as_os_str().as_encoded_bytes().ends_with(b" (deleted)");
        // A renamed file keeps its descriptor under the new name. Every source is mounted at its
        // own path too (a second view of the HOME only adds places), so that name is no mount.
        let renamed = at.is_some() && !mounts.iter().any(|(_, at)| *at == link);
        if !deleted && !renamed {
            return None;
        }
        let folder = file_metadata(fd.as_raw_fd()).is_ok_and(|m| m.is_dir());
        Some(at.map_or("other", |at| source_kind(&at, folder, paths)))
    })
}

/// Which kind of place `at` is: a fixed word for the log.
fn source_kind(at: &Path, folder: bool, paths: &Paths) -> &'static str {
    let claude = paths.home.join(".claude");
    if at == paths.cwd {
        "chat_folder"
    } else if at == paths.tmp || at == paths.claude_tmp_project {
        "temp_folder"
    } else if at.starts_with(&paths.claude_project) {
        "claude_project"
    } else if at.starts_with(&claude) {
        if folder { "claude_folder" } else { "claude_file" }
    } else if at.starts_with(&paths.home) {
        if folder { "home_folder" } else { "home_file" }
    } else {
        "other"
    }
}

/// One try of [`run`], and what to try again with when a pinned source was replaced before the
/// program could start.
async fn attempt(
    options: &Options,
    signals: [Signal; 3],
) -> (Result<i32>, Option<(&'static str, [Signal; 3])>) {
    let mut retry = None;
    let result = attempt_inner(options, signals, &mut retry).await;
    (result, retry)
}

async fn attempt_inner(
    options: &Options,
    signals: [Signal; 3],
    retry: &mut Option<(&'static str, [Signal; 3])>,
) -> Result<i32> {
    let paths = &options.paths;
    let (policy, denies) = remote_policy(paths)?;
    let writable = [
        paths.cwd.clone(),
        paths.tmp.clone(),
        paths.claude_tmp_project.clone(),
        paths.claude_project.clone(),
    ];
    // std's UnixStream::pair uses SOCK_STREAM | SOCK_CLOEXEC on Linux. Create
    // it before opening pinned executable fds so fd 3 is occupied and can
    // never be overwritten by the handoff dup2.
    let (parent, child_end) = UnixStream::pair().map_err(|e| e.to_string())?;
    if parent.as_raw_fd() < 3 || child_end.as_raw_fd() < 3 {
        return Err("standard streams must be open".into());
    }
    let (exe_fd, exe) = executable(&denies, &writable)?;
    let bwrap_fd = open_bwrap()?;
    let prefix = init_prefix(
        &exe,
        crate::daemon_parts::daemon_prefix(),
        3,
        options.proxy_port,
        options.api,
    )?;
    // The snapshot precedes the bwrap clone. Only unsandboxed host processes
    // can add mounts in that window, and they already have full host access.
    // After cloning, seccomp and user namespaces block sandbox mounts; the
    // only sandbox-triggered propagation path is automount. The plan refuses
    // all autofs outside /proc and /dev, which bwrap replaces. Systemd's
    // binfmt_misc automount under /proc/sys is unaffected. Mount IDs come from
    // O_PATH + /proc/self/fdinfo in this keeper, never from deepest-path guesses.
    let mut mountinfo = Vec::new();
    std::fs::File::open("/proc/self/mountinfo")
        .map_err(|e| format!("cannot read mountinfo: {e}"))?
        .take(4 * 1024 * 1024 + 1)
        .read_to_end(&mut mountinfo)
        .map_err(|e| format!("cannot read mountinfo: {e}"))?;
    if mountinfo.len() > 4 * 1024 * 1024 {
        return Err("mountinfo exceeds 4 MiB".into());
    }
    let mountinfo = String::from_utf8(mountinfo).map_err(|_| "mountinfo is not UTF-8")?;
    let (mut argv, bind_fds) = match bwrap::plan(paths, &denies, &mountinfo, &prefix) {
        Ok(plan) => plan,
        Err(error) => {
            if changed_while_planning(&error) {
                *retry = Some(("while_planning", signals));
            }
            return Err(error);
        }
    };
    let separator =
        argv.iter().position(|arg| arg == "--").ok_or("bwrap plan has no command separator")?;
    argv.splice(
        separator..separator,
        ["--ro-bind-fd".into(), exe_fd.as_raw_fd().to_string(), exe.to_string_lossy().into_owned()],
    );
    argv.push(options.program.clone());
    argv.extend(options.args.iter().cloned());
    let pinned_argv = argv.clone();
    let child_fd = child_end.as_raw_fd();
    let keeper_pid =
        libc::pid_t::try_from(std::process::id()).map_err(|_| "keeper pid out of range")?;
    let bwrap_raw = bwrap_fd.as_raw_fd();
    let inherited: Vec<_> = bind_fds
        .iter()
        .map(AsRawFd::as_raw_fd)
        .chain(std::iter::once(exe_fd.as_raw_fd()))
        .collect();
    let bwrap_path = format!("/proc/self/fd/{}", bwrap_fd.as_raw_fd());
    let mut command = Command::new(bwrap_path);
    crate::linux_sandbox::scrub_loader_env(&mut command);
    // bwrap passes inherited non-CLOEXEC fds to its command; bind fds are
    // consumed by the mount plan, and init closes the handoff before exec.
    command
        .args(argv)
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .kill_on_drop(true);
    // SAFETY: pre_exec only uses async-signal-safe libc calls and finite fd
    // iteration. All referenced fds remain owned until spawn completes.
    unsafe {
        command.pre_exec(move || {
            // Cover keeper death before bwrap installs --die-with-parent itself.
            if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL, 0, 0, 0) != 0 {
                return Err(io::Error::last_os_error());
            }
            if libc::getppid() != keeper_pid {
                return Err(io::Error::from_raw_os_error(libc::ECHILD));
            }
            if libc::dup2(child_fd, 3) < 0 || libc::fcntl(3, libc::F_SETFD, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            if libc::fcntl(bwrap_raw, libc::F_SETFD, 0) < 0 {
                return Err(io::Error::last_os_error());
            }
            for fd in &inherited {
                if libc::fcntl(*fd, libc::F_SETFD, 0) < 0 {
                    return Err(io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
    let mut child = command.spawn().map_err(|e| format!("start bwrap: {e}"))?;
    let pidfd =
        open_pidfd(child.id().ok_or("bwrap has no PID")?).map_err(|e| format!("pin bwrap: {e}"))?;
    drop(child_end);
    drop(exe_fd);
    drop(bwrap_fd);
    let relay_stop = CancellationToken::new();
    let relay = tokio::spawn(forward_signals(pidfd, signals, relay_stop.clone()));
    let mut pinned = Some(bind_fds);
    let result =
        session(&mut child, parent, options, policy, relay_stop.clone(), &mut pinned).await;
    let replaced = pinned.and_then(|fds| replaced_source(&pinned_argv, &fds, paths));
    relay_stop.cancel();
    let relay_result = relay.await.map_err(|e| format!("signal relay: {e}"))?;
    let result = match (result, relay_result) {
        (Err(error), Ok((signals, false))) => {
            *retry = replaced.map(|kind| (kind, signals));
            Err(error)
        }
        (Err(error), _) => Err(error),
        (Ok(code), Ok(_)) => Ok(code),
        (Ok(_), Err(error)) => Err(error),
    };
    if result.is_err() {
        let _ = tokio::time::timeout(Duration::from_secs(5), child.kill()).await;
    }
    result
}
pub fn main(args: Vec<OsString>) -> ! {
    let result = parse(args).and_then(|options| {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| e.to_string())?;
        let result = runtime.block_on(run(options));
        // DNS may still occupy Tokio's blocking pool. Do not wait for it after
        // the child exits: process exit stops remaining host-side work.
        runtime.shutdown_background();
        result
    });
    let code = result.unwrap_or_else(|error| {
        eprintln!("remote sandbox keeper: {error}");
        125
    });
    std::process::exit(code) // crash-allow: keeper returns the sandbox status to its launcher
}
/// Table loops stop at finite input exhaustion. Socket connects have a two-second
/// deadline; listeners are only inspected, never accepted, and all fds are RAII-owned.
#[cfg(test)]
#[path = "keeper_tests.rs"]
mod tests;
