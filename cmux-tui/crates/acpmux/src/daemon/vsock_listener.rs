//! Linux `AF_VSOCK` guest transport for Cloud v3 VMs (`--cloud-v3-guest` / `--vsock-port`).
//!
//! Non-blocking `AF_VSOCK` stream listener (`VMADDR_CID_ANY`, default port `5200`) on Tokio's
//! epoll reactor via `AsyncFd<OwnedFd>` (zero extra deps, threads, or idle timers). Peers are
//! fail-closed checked against `[VMADDR_CID_HOST]` (`2`) and served via `server::serve_connection`.

use crate::hub::Hub;
use anyhow::Result;
use std::sync::{Arc, Mutex};
#[cfg(any(target_os = "linux", test))]
use {
    futures_util::StreamExt as _,
    tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt as _},
    tokio::sync::mpsc,
    tokio_util::codec::{FramedRead, LinesCodec},
};

pub(crate) const DEFAULT_VSOCK_PORT: u32 = 5200;
pub(crate) const VSOCK_PORT_ENV: &str = "ACPMUX_VSOCK_PORT";
pub(crate) const VMADDR_CID_HOST: u32 = 2;
#[cfg(any(target_os = "linux", test))]
pub(crate) const AF_VSOCK: libc::c_int = 40;
#[cfg(any(target_os = "linux", test))]
pub(crate) const VMADDR_CID_ANY: u32 = u32::MAX;
#[cfg(target_os = "linux")]
const MAX_CONCURRENT_CONNECTIONS: usize = 256;

/// Linux `<linux/vm_sockets.h>` `struct sockaddr_vm` (16 bytes, `#[repr(C)]`).
#[cfg(any(target_os = "linux", test))]
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct SockAddrVm {
    pub svm_family: u16,
    pub svm_reserved1: u16,
    pub svm_port: u32,
    pub svm_cid: u32,
    pub svm_flags: u8,
    pub svm_zero: [u8; 3],
}

#[cfg(any(target_os = "linux", test))]
impl SockAddrVm {
    pub(crate) fn any(port: u32) -> Self {
        let mut addr = Self::default();
        addr.svm_family = AF_VSOCK as u16;
        addr.svm_port = port;
        addr.svm_cid = VMADDR_CID_ANY;
        addr
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) struct VsockConfig {
    pub port: u32,
    pub allowed_cids: Vec<u32>,
}

impl VsockConfig {
    pub(crate) fn host_only(port: u32) -> Result<Self> {
        Ok(Self { port: validate_port(port)?, allowed_cids: vec![VMADDR_CID_HOST] })
    }
}

static CONFIGURED: Mutex<Option<VsockConfig>> = Mutex::new(None);
pub(crate) fn configure(cfg: Option<VsockConfig>) {
    *CONFIGURED.lock().unwrap_or_else(|e| e.into_inner()) = cfg;
}
pub(crate) fn configured() -> Option<VsockConfig> {
    CONFIGURED.lock().unwrap_or_else(|e| e.into_inner()).clone()
}
pub(crate) fn validate_port(port: u32) -> Result<u32> {
    anyhow::ensure!(port != 0, "vsock port must be non-zero");
    Ok(port)
}

/// Precedence: `--vsock-port` > `ACPMUX_VSOCK_PORT` > `--cloud-v3-guest` default (`5200`).
pub(crate) fn resolve_port(
    cloud_v3_guest: bool,
    vsock_port: Option<u32>,
    env_port: Option<&str>,
) -> Result<Option<u32>> {
    let port = if let Some(port) = vsock_port {
        Some(validate_port(port)?)
    } else if let Some(raw) = env_port.map(str::trim).filter(|s| !s.is_empty()) {
        let p: u32 =
            raw.parse().map_err(|_| anyhow::anyhow!("invalid {VSOCK_PORT_ENV}: {raw:?}"))?;
        Some(validate_port(p)?)
    } else if cloud_v3_guest {
        Some(DEFAULT_VSOCK_PORT)
    } else {
        None
    };
    #[cfg(not(target_os = "linux"))]
    anyhow::ensure!(port.is_none(), "AF_VSOCK guest transport is only supported on Linux");
    Ok(port)
}

/// Fail-closed peer CID verification: only CIDs present in `allowed` are admitted.
#[cfg(any(target_os = "linux", test))]
pub(crate) fn peer_cid_allowed(peer_cid: u32, allowed: &[u32]) -> bool {
    !allowed.is_empty() && allowed.contains(&peer_cid)
}

/// Serves one accepted stream over newline-delimited JSON-RPC via `server::serve_connection`.
#[cfg(any(target_os = "linux", test))]
pub(crate) async fn serve_io<R, W>(hub: Arc<Hub>, rd: R, mut wr: W)
where
    R: AsyncRead + Unpin + Send + 'static,
    W: AsyncWrite + Unpin + Send + 'static,
{
    let (in_tx, in_rx) = mpsc::channel::<String>(256);
    let (out_tx, mut out_rx) = mpsc::channel::<String>(4096);
    let reader = async move {
        let codec = LinesCodec::new_with_max_length(crate::server::WS_MAX_MESSAGE_BYTES);
        let mut lines = FramedRead::new(rd, codec);
        while let Some(Ok(line)) = lines.next().await {
            if in_tx.send(line).await.is_err() {
                break;
            }
        }
    };
    let writer = async move {
        while let Some(line) = out_rx.recv().await {
            if wr.write_all(line.as_bytes()).await.is_err() {
                break;
            }
        }
        let _ = wr.shutdown().await;
    };
    tokio::join!(reader, crate::server::serve_connection(hub, in_rx, out_tx), writer);
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use std::io::{self, Error, ErrorKind};
    use std::os::fd::{AsRawFd as _, FromRawFd as _, OwnedFd};
    use std::pin::Pin;
    use std::task::{Context, Poll, ready};
    use std::time::Duration;
    use tokio::io::{Interest, ReadBuf, unix::AsyncFd};
    use tokio::sync::Semaphore;

    pub(crate) struct BoundVsock {
        fd: AsyncFd<OwnedFd>,
        cfg: VsockConfig,
    }
    struct VsockReadHalf(Arc<AsyncFd<OwnedFd>>);
    struct VsockWriteHalf(Arc<AsyncFd<OwnedFd>>);

    fn nb_retry(rc: isize, clear: impl FnOnce()) -> Option<io::Result<usize>> {
        if rc >= 0 {
            return Some(Ok(rc as usize));
        }
        let err = Error::last_os_error();
        if err.kind() == ErrorKind::WouldBlock {
            clear();
            return None;
        }
        (err.kind() != ErrorKind::Interrupted).then_some(Err(err))
    }

    fn sys_check(rc: libc::c_int, op: &str, port: u32) -> Result<()> {
        anyhow::ensure!(rc >= 0, "AF_VSOCK {op} failed on port {port}: {}", Error::last_os_error());
        Ok(())
    }

    impl BoundVsock {
        pub(crate) fn bind(cfg: VsockConfig) -> Result<Self> {
            validate_port(cfg.port)?;
            let flags = libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC;
            // SAFETY: valid AF_VSOCK stream socket flags; returns fd or -1.
            let raw = unsafe { libc::socket(AF_VSOCK, flags, 0) };
            sys_check(raw, "socket", cfg.port)?;
            // SAFETY: `raw` is a fresh fd owned exclusively here.
            let owned = unsafe { OwnedFd::from_raw_fd(raw) };
            let addr = SockAddrVm::any(cfg.port);
            let len = std::mem::size_of::<SockAddrVm>() as libc::socklen_t;
            // SAFETY: `addr` is `#[repr(C)]` matching Linux `sockaddr_vm` (16 bytes).
            let bound = unsafe { libc::bind(raw, (&raw const addr).cast(), len) };
            sys_check(bound, "bind", cfg.port)?;
            // SAFETY: `raw` is a bound AF_VSOCK stream socket.
            sys_check(unsafe { libc::listen(raw, 128) }, "listen", cfg.port)?;
            #[allow(deprecated)]
            let fd = AsyncFd::with_interest(owned, Interest::READABLE)?;
            tracing::info!(port = cfg.port, cids = ?cfg.allowed_cids, "acpmux: AF_VSOCK bound");
            Ok(Self { fd, cfg })
        }

        async fn accept(&self) -> io::Result<(VsockReadHalf, VsockWriteHalf, u32)> {
            loop {
                let mut guard = self.fd.readable().await?;
                let mut addr = SockAddrVm::default();
                let mut len = std::mem::size_of::<SockAddrVm>() as libc::socklen_t;
                let flags = libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC;
                // SAFETY: `addr` and `len` are valid writable out-parameters for `accept4`.
                let raw = unsafe {
                    libc::accept4(
                        self.fd.get_ref().as_raw_fd(),
                        (&raw mut addr).cast(),
                        &raw mut len,
                        flags,
                    )
                };
                let Some(res) = nb_retry(raw as isize, || guard.clear_ready()) else { continue };
                // SAFETY: `res?` is a freshly accepted non-blocking fd owned exclusively here.
                let owned = unsafe { OwnedFd::from_raw_fd(res? as libc::c_int) };
                if (len as usize) < std::mem::size_of::<SockAddrVm>()
                    || addr.svm_family != AF_VSOCK as u16
                {
                    return Err(Error::new(ErrorKind::InvalidData, "invalid sockaddr_vm peer"));
                }
                let rw = Interest::READABLE | Interest::WRITABLE;
                #[allow(deprecated)]
                let fd = Arc::new(AsyncFd::with_interest(owned, rw)?);
                return Ok((VsockReadHalf(fd.clone()), VsockWriteHalf(fd), addr.svm_cid));
            }
        }

        pub(crate) async fn serve(self, hub: Arc<Hub>) -> Result<()> {
            let slots = Arc::new(Semaphore::new(MAX_CONCURRENT_CONNECTIONS));
            loop {
                let Ok(permit) = slots.clone().acquire_owned().await else { return Ok(()) };
                let (rd, wr, peer_cid) = match self.accept().await {
                    Ok(conn) => conn,
                    Err(error) => {
                        drop(permit);
                        tracing::warn!(%error, "acpmux: AF_VSOCK accept failed");
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        continue;
                    }
                };
                if !peer_cid_allowed(peer_cid, &self.cfg.allowed_cids) {
                    tracing::warn!(peer_cid, "acpmux: refused AF_VSOCK peer CID");
                    drop(permit);
                    continue;
                }
                let conn_hub = hub.clone();
                hub.scope.spawn_until_cancelled("vsock-conn", async move {
                    let _permit = permit;
                    serve_io(conn_hub, rd, wr).await;
                });
            }
        }
    }

    impl AsyncRead for VsockReadHalf {
        fn poll_read(
            self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &mut ReadBuf<'_>,
        ) -> Poll<io::Result<()>> {
            if buf.remaining() == 0 {
                return Poll::Ready(Ok(()));
            }
            loop {
                let mut guard = ready!(self.0.poll_read_ready(cx))?;
                let dst = buf.initialize_unfilled();
                let fd = self.0.get_ref().as_raw_fd();
                // SAFETY: reading from valid non-blocking socket fd into initialized slice.
                let n = unsafe { libc::read(fd, dst.as_mut_ptr().cast(), dst.len()) };
                if let Some(res) = nb_retry(n, || guard.clear_ready()) {
                    return Poll::Ready(res.map(|k| buf.advance(k)));
                }
            }
        }
    }

    impl AsyncWrite for VsockWriteHalf {
        fn poll_write(
            self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            buf: &[u8],
        ) -> Poll<io::Result<usize>> {
            loop {
                let mut guard = ready!(self.0.poll_write_ready(cx))?;
                let fd = self.0.get_ref().as_raw_fd();
                // SAFETY: sending from valid slice to non-blocking socket fd with MSG_NOSIGNAL.
                let n =
                    unsafe { libc::send(fd, buf.as_ptr().cast(), buf.len(), libc::MSG_NOSIGNAL) };
                if let Some(res) = nb_retry(n, || guard.clear_ready()) {
                    return Poll::Ready(res);
                }
            }
        }

        fn poll_flush(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            Poll::Ready(Ok(()))
        }

        fn poll_shutdown(self: Pin<&mut Self>, _cx: &mut Context<'_>) -> Poll<io::Result<()>> {
            // SAFETY: valid owned socket fd; SHUT_WR half-closes the write side.
            if unsafe { libc::shutdown(self.0.get_ref().as_raw_fd(), libc::SHUT_WR) } < 0 {
                let err = Error::last_os_error();
                if err.raw_os_error() != Some(libc::ENOTCONN) {
                    return Poll::Ready(Err(err));
                }
            }
            Poll::Ready(Ok(()))
        }
    }
}

#[cfg(not(target_os = "linux"))]
mod non_linux {
    use super::*;
    pub(crate) struct BoundVsock;
    impl BoundVsock {
        pub(crate) fn bind(_cfg: VsockConfig) -> Result<Self> {
            anyhow::bail!("AF_VSOCK guest transport is only supported on Linux")
        }
        pub(crate) async fn serve(self, _hub: Arc<Hub>) -> Result<()> {
            Ok(())
        }
    }
}

#[cfg(target_os = "linux")]
pub(crate) use linux::BoundVsock;
#[cfg(not(target_os = "linux"))]
pub(crate) use non_linux::BoundVsock;

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    use std::mem::{align_of, size_of};
    use std::time::Duration;

    #[test]
    fn sockaddr_vm_layout_matches_linux_abi() {
        assert_eq!((size_of::<SockAddrVm>(), align_of::<SockAddrVm>()), (16, 4));
        #[cfg(target_os = "linux")]
        {
            assert_eq!(size_of::<SockAddrVm>(), size_of::<libc::sockaddr_vm>());
            assert_eq!(AF_VSOCK, libc::AF_VSOCK);
            assert_eq!(
                (VMADDR_CID_ANY, VMADDR_CID_HOST),
                (libc::VMADDR_CID_ANY, libc::VMADDR_CID_HOST)
            );
        }
        let a = SockAddrVm::any(DEFAULT_VSOCK_PORT);
        assert_eq!(a.svm_family, AF_VSOCK as u16);
        assert_eq!((a.svm_port, a.svm_cid), (DEFAULT_VSOCK_PORT, VMADDR_CID_ANY));
        assert_eq!((a.svm_reserved1, a.svm_flags, a.svm_zero), (0, 0, [0; 3]));
    }

    #[test]
    fn peer_cid_allowlist_enforces_host_only_fail_closed() {
        let cfg = VsockConfig::host_only(DEFAULT_VSOCK_PORT).unwrap();
        assert!(peer_cid_allowed(VMADDR_CID_HOST, &cfg.allowed_cids));
        for cid in [0, 1, 3, 42, VMADDR_CID_ANY] {
            assert!(!peer_cid_allowed(cid, &cfg.allowed_cids), "cid={cid}");
        }
        assert!(!peer_cid_allowed(VMADDR_CID_HOST, &[]));
        assert!(peer_cid_allowed(7, &[2, 7]) && !peer_cid_allowed(8, &[2, 7]));
    }

    #[test]
    fn resolve_port_validates_flags_env_and_rejects_zero() {
        assert_eq!(resolve_port(false, None, None).unwrap(), None);
        assert!(validate_port(0).is_err() && VsockConfig::host_only(0).is_err());
        for bad in [
            resolve_port(false, Some(0), None),
            resolve_port(true, Some(0), None),
            resolve_port(false, None, Some("0")),
            resolve_port(false, None, Some("bad")),
        ] {
            assert!(bad.is_err());
        }
        #[cfg(target_os = "linux")]
        {
            assert_eq!(resolve_port(true, None, None).unwrap(), Some(DEFAULT_VSOCK_PORT));
            assert_eq!(resolve_port(false, None, Some("5300")).unwrap(), Some(5300));
            assert_eq!(resolve_port(true, None, Some("5300")).unwrap(), Some(5300));
            assert_eq!(resolve_port(true, Some(5400), Some("5300")).unwrap(), Some(5400));
        }
        #[cfg(not(target_os = "linux"))]
        assert!(
            resolve_port(true, None, None).is_err()
                && resolve_port(false, Some(5200), None).is_err()
        );
    }

    #[tokio::test]
    async fn serve_io_serves_json_rpc_and_exits_on_eof_or_cancel() {
        use tokio::io::{AsyncBufReadExt as _, BufReader};

        let mut cfg = crate::config::Config::default();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        let hub = Hub::new(cfg, store);
        let (client, server) = tokio::io::duplex(8192);
        let (srv_rd, srv_wr) = tokio::io::split(server);
        let task =
            hub.scope.spawn_until_cancelled("vsock-test", serve_io(hub.clone(), srv_rd, srv_wr));
        let (cli_rd, mut cli_wr) = tokio::io::split(client);
        let mut cli_lines = BufReader::new(cli_rd).lines();
        let req = b"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n";
        cli_wr.write_all(req).await.unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(5), cli_lines.next_line())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&reply).unwrap();
        assert_eq!(parsed["id"], 1);
        assert!(parsed.get("result").is_some(), "unexpected reply: {reply}");
        drop((cli_wr, cli_lines));
        tokio::time::timeout(Duration::from_secs(5), task).await.unwrap().unwrap();

        let (_c2, s2) = tokio::io::duplex(1024);
        let (rd2, wr2) = tokio::io::split(s2);
        let task2 =
            hub.scope.spawn_until_cancelled("vsock-cancel", serve_io(hub.clone(), rd2, wr2));
        let _ = hub.scope.close(Duration::from_secs(5)).await;
        tokio::time::timeout(Duration::from_secs(5), task2).await.unwrap().unwrap();
    }
}
