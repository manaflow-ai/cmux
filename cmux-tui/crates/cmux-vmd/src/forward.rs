//! Port forwards: a serve machine's port reachable on the host like a local dev server (RFD 0144
//! piece 5, "Dev servers and services: forwarded like local").
//!
//! `POST /v1/machines/{id}/ports {port}` opens a TCP listener on the host's forward address
//! (127.0.0.1 unless the daemon was started with another; never every interface by default:
//! "Never public by default") on an ephemeral port. Each connection to it is proxied to the
//! guest's `port`.
//!
//! The upstream connection is made from inside the machine's network namespace (a socket keeps
//! the namespace it was created in), straight to the guest over its tap. So the host firewall
//! needs no inbound rule: guests stay unreachable from anywhere but this daemon, and only on the
//! ports a forward names.
//!
//! A connection wakes a paused machine (the same resume-on-demand path a guest call takes) and
//! holds it busy while it is open, so an idle pause never lands mid-connection; the idle window
//! starts again when the last connection closes. A forward closes with its machine.

use std::collections::BTreeMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use serde::Serialize;
use tokio::net::{TcpListener, TcpStream};

use crate::host::{Host, VmdError};

/// How long a proxied connection waits for the guest to accept.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// How often forwards of deleted machines are swept (a delete through another route, such as the
/// own-host contract, does not close them itself).
const SWEEP_EVERY: Duration = Duration::from_secs(5);

/// Where a forwarded connection goes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Upstream {
    /// `addr` as seen from inside network namespace `netns` (`/run/netns/<netns>`).
    Netns { netns: String, addr: SocketAddr },
    /// `addr` from the host's own namespace (tests, or a backend without namespaces).
    Direct(SocketAddr),
}

/// What forwards need from the machines behind them.
#[async_trait]
pub trait ForwardBackend: Send + Sync + 'static {
    /// Where `port` on machine `id` is reached; [`VmdError::MachineNotFound`] once it is gone.
    fn upstream(&self, id: &str, port: u16) -> Result<Upstream, VmdError>;
    /// Resume `id` if it is paused and keep it busy (no idle pause) until the guard drops.
    async fn hold_awake(&self, id: &str) -> Result<Box<dyn Send>, VmdError>;
}

#[async_trait]
impl ForwardBackend for Arc<Host> {
    fn upstream(&self, id: &str, port: u16) -> Result<Upstream, VmdError> {
        let m = self.get(id)?;
        let slot = crate::net::Slot { n: m.slot };
        let ip: Ipv4Addr =
            crate::net::GUEST_IP.parse().map_err(|e| VmdError::Backend(anyhow::anyhow!("{e}")))?;
        Ok(Upstream::Netns { netns: slot.netns(), addr: SocketAddr::new(ip.into(), port) })
    }

    async fn hold_awake(&self, id: &str) -> Result<Box<dyn Send>, VmdError> {
        Ok(Box::new(Host::hold_awake(self, id).await?))
    }
}

/// One open forward, as the API lists it.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ForwardInfo {
    pub machine: String,
    /// The guest's port.
    pub port: u16,
    pub protocol: &'static str,
    /// Where the host listens for it.
    pub host_addr: String,
    pub url: String,
    pub created_unix_ms: u64,
}

struct Open {
    info: ForwardInfo,
    /// Owns the accept loop and every connection; dropping it closes them all.
    _scope: cmux_scope::Scope,
}

/// Every open forward on this host.
pub struct Forwards<B: ForwardBackend> {
    backend: B,
    bind: IpAddr,
    open: Mutex<BTreeMap<(String, u16), Open>>,
    scope: cmux_scope::Scope,
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

impl<B: ForwardBackend + Clone> Forwards<B> {
    /// Forwards listening on `bind` (127.0.0.1 by default in the daemon). Starts the sweeper that
    /// closes forwards of machines that are gone.
    pub fn new(backend: B, bind: IpAddr) -> Arc<Self> {
        let me = Arc::new(Self {
            backend,
            bind,
            open: Mutex::default(),
            scope: cmux_scope::Scope::new("cmux-vmd forwards"),
        });
        let weak = Arc::downgrade(&me);
        me.scope.spawn_until_cancelled("forward-sweep", async move {
            loop {
                tokio::time::sleep(SWEEP_EVERY).await;
                let Some(me) = weak.upgrade() else { return };
                me.sweep();
            }
        });
        me
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, BTreeMap<(String, u16), Open>> {
        self.open.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Close the forwards of every machine the backend no longer has.
    pub fn sweep(&self) {
        let gone: Vec<(String, u16)> = self
            .lock()
            .keys()
            .filter(|(id, port)| {
                matches!(self.backend.upstream(id, *port), Err(VmdError::MachineNotFound))
            })
            .cloned()
            .collect();
        let mut open = self.lock();
        for key in gone {
            open.remove(&key);
        }
    }

    /// Forward `port` on machine `id`; an existing forward of it is returned as it is.
    pub async fn open(&self, id: &str, port: u16) -> Result<ForwardInfo, VmdError> {
        if port == 0 {
            return Err(VmdError::InvalidInput("port must be 1 to 65535".into()));
        }
        self.backend.upstream(id, port)?;
        let key = (id.to_owned(), port);
        if let Some(o) = self.lock().get(&key) {
            return Ok(o.info.clone());
        }
        let listener = TcpListener::bind(SocketAddr::new(self.bind, 0))
            .await
            .map_err(|e| VmdError::Backend(anyhow::anyhow!("bind a forward listener: {e}")))?;
        let local = listener.local_addr().map_err(|e| VmdError::Backend(e.into()))?;
        let info = ForwardInfo {
            machine: id.to_owned(),
            port,
            protocol: "tcp",
            host_addr: local.to_string(),
            url: format!("http://{local}"),
            created_unix_ms: now_ms(),
        };
        let scope = self.scope.child("cmux-vmd forward");
        let conns = scope.child("cmux-vmd forward connections");
        let backend = self.backend.clone();
        let mid = id.to_owned();
        scope.spawn_until_cancelled("forward-accept", async move {
            // The connection scope lives as long as the accept loop, which the forward's scope owns.
            let conns = conns;
            loop {
                let Ok((client, _)) = listener.accept().await else { continue };
                let (backend, mid) = (backend.clone(), mid.clone());
                conns.spawn_until_cancelled("forward-conn", async move {
                    if let Err(e) = serve(&backend, &mid, port, client).await {
                        eprintln!("cmux-vmd: forward {mid}:{port}: {e}");
                    }
                });
            }
        });
        let mut open = self.lock();
        // Two opens raced: keep the first, drop this one's listener with its scope.
        let kept = open.entry(key).or_insert(Open { info, _scope: scope });
        Ok(kept.info.clone())
    }

    /// The open forwards of machine `id`, by guest port.
    pub fn list(&self, id: &str) -> Vec<ForwardInfo> {
        self.lock().values().filter(|o| o.info.machine == id).map(|o| o.info.clone()).collect()
    }

    /// Close the forward of `port` on `id`. False when none was open.
    pub fn close(&self, id: &str, port: u16) -> bool {
        self.lock().remove(&(id.to_owned(), port)).is_some()
    }

    /// Close every forward of machine `id` (it was deleted).
    pub fn close_machine(&self, id: &str) {
        self.lock().retain(|(m, _), _| m != id);
    }
}

/// Proxy one client connection: wake the machine, connect to the guest, copy both ways.
async fn serve<B: ForwardBackend>(
    backend: &B,
    id: &str,
    port: u16,
    mut client: TcpStream,
) -> anyhow::Result<()> {
    let _awake = backend.hold_awake(id).await.map_err(|e| anyhow::anyhow!("wake: {e}"))?;
    let upstream = backend.upstream(id, port).map_err(|e| anyhow::anyhow!("{e}"))?;
    let mut guest = connect(upstream).await?;
    let _ = client.set_nodelay(true);
    let _ = guest.set_nodelay(true);
    tokio::io::copy_bidirectional(&mut client, &mut guest).await?;
    Ok(())
}

async fn connect(upstream: Upstream) -> io::Result<TcpStream> {
    match upstream {
        Upstream::Direct(addr) => tokio::time::timeout(CONNECT_TIMEOUT, TcpStream::connect(addr))
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "guest did not accept"))?,
        Upstream::Netns { netns, addr } => {
            let (tx, rx) = tokio::sync::oneshot::channel();
            // A thread of its own: setns(2) moves only the calling thread, which then ends.
            std::thread::Builder::new().name("vmd-fwd-connect".into()).spawn(move || {
                let _ = tx.send(connect_in_netns(&netns, addr));
            })?;
            let stream = rx.await.map_err(|_| io::Error::other("netns connect thread died"))??;
            stream.set_nonblocking(true)?;
            TcpStream::from_std(stream)
        }
    }
}

#[cfg(target_os = "linux")]
fn connect_in_netns(netns: &str, addr: SocketAddr) -> io::Result<std::net::TcpStream> {
    use std::os::fd::AsRawFd as _;
    if netns.contains('/') || netns.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "bad netns name"));
    }
    let ns = std::fs::File::open(format!("/run/netns/{netns}"))?;
    // SAFETY: setns(2) on an open namespace fd; it changes only this short-lived thread.
    if unsafe { libc::setns(ns.as_raw_fd(), libc::CLONE_NEWNET) } != 0 {
        return Err(io::Error::last_os_error());
    }
    std::net::TcpStream::connect_timeout(&addr, CONNECT_TIMEOUT)
}

/// Network namespaces are Linux's; a host build elsewhere (a Mac's clippy) refuses.
#[cfg(not(target_os = "linux"))]
fn connect_in_netns(netns: &str, _addr: SocketAddr) -> io::Result<std::net::TcpStream> {
    if netns.contains('/') || netns.is_empty() {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "bad netns name"));
    }
    Err(io::Error::new(io::ErrorKind::Unsupported, "network namespaces are Linux-only"))
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    use super::*;

    /// Machines by id, each forwarding to one loopback echo server; counts wakes and live holds.
    #[derive(Clone, Default)]
    struct Fake {
        machines: Arc<Mutex<HashMap<String, SocketAddr>>>,
        wakes: Arc<AtomicUsize>,
        held: Arc<AtomicUsize>,
    }

    struct Hold(Arc<AtomicUsize>);
    impl Drop for Hold {
        fn drop(&mut self) {
            self.0.fetch_sub(1, Ordering::SeqCst);
        }
    }

    #[async_trait]
    impl ForwardBackend for Fake {
        fn upstream(&self, id: &str, port: u16) -> Result<Upstream, VmdError> {
            let m = self.machines.lock().unwrap();
            let addr = m.get(id).ok_or(VmdError::MachineNotFound)?;
            Ok(Upstream::Direct(SocketAddr::new(
                addr.ip(),
                if port == 1 { 1 } else { addr.port() },
            )))
        }
        async fn hold_awake(&self, id: &str) -> Result<Box<dyn Send>, VmdError> {
            if !self.machines.lock().unwrap().contains_key(id) {
                return Err(VmdError::MachineNotFound);
            }
            self.wakes.fetch_add(1, Ordering::SeqCst);
            self.held.fetch_add(1, Ordering::SeqCst);
            Ok(Box::new(Hold(self.held.clone())))
        }
    }

    async fn echo() -> SocketAddr {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            loop {
                let (mut s, _) = l.accept().await.unwrap();
                tokio::spawn(async move {
                    let (mut r, mut w) = s.split();
                    let _ = tokio::io::copy(&mut r, &mut w).await;
                });
            }
        });
        addr
    }

    async fn round_trip(addr: &str, msg: &[u8]) -> io::Result<Vec<u8>> {
        let mut s = TcpStream::connect(addr).await?;
        s.write_all(msg).await?;
        let mut buf = vec![0u8; msg.len()];
        tokio::time::timeout(Duration::from_secs(5), s.read_exact(&mut buf)).await??;
        Ok(buf)
    }

    fn loopback() -> IpAddr {
        IpAddr::V4(Ipv4Addr::LOCALHOST)
    }

    #[tokio::test]
    async fn proxies_to_the_guest_and_wakes_it() {
        let fake = Fake::default();
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m1".into(), addr);
        let fw = Forwards::new(fake.clone(), loopback());
        let info = fw.open("m1", 3000).await.unwrap();
        assert!(info.host_addr.starts_with("127.0.0.1:"), "{info:?}");
        assert_eq!(info.url, format!("http://{}", info.host_addr));
        assert_eq!(round_trip(&info.host_addr, b"hello").await.unwrap(), b"hello");
        assert_eq!(fake.wakes.load(Ordering::SeqCst), 1);
        // Opening it again returns the same forward.
        assert_eq!(fw.open("m1", 3000).await.unwrap(), info);
    }

    #[tokio::test]
    async fn holds_the_machine_awake_only_while_connected() {
        let fake = Fake::default();
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m1".into(), addr);
        let fw = Forwards::new(fake.clone(), loopback());
        let info = fw.open("m1", 80).await.unwrap();
        let mut s = TcpStream::connect(&info.host_addr).await.unwrap();
        s.write_all(b"x").await.unwrap();
        let mut b = [0u8; 1];
        s.read_exact(&mut b).await.unwrap();
        assert_eq!(fake.held.load(Ordering::SeqCst), 1);
        drop(s);
        for _ in 0..200 {
            if fake.held.load(Ordering::SeqCst) == 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(fake.held.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn list_and_close() {
        let fake = Fake::default();
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m1".into(), addr);
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m2".into(), addr);
        let fw = Forwards::new(fake, loopback());
        let a = fw.open("m1", 3000).await.unwrap();
        fw.open("m1", 5173).await.unwrap();
        fw.open("m2", 3000).await.unwrap();
        let ports: Vec<u16> = fw.list("m1").iter().map(|f| f.port).collect();
        assert_eq!(ports, vec![3000, 5173]);
        assert!(fw.close("m1", 3000));
        assert!(!fw.close("m1", 3000));
        assert_eq!(fw.list("m1").len(), 1);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(round_trip(&a.host_addr, b"x").await.is_err(), "a closed forward still answered");
    }

    #[tokio::test]
    async fn closes_with_its_machine() {
        let fake = Fake::default();
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m1".into(), addr);
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m2".into(), addr);
        let fw = Forwards::new(fake.clone(), loopback());
        let a = fw.open("m1", 3000).await.unwrap();
        let b = fw.open("m2", 3000).await.unwrap();
        // Deleted through the API: closed at once.
        fw.close_machine("m1");
        // Deleted some other way: the sweep closes it.
        fake.machines.lock().unwrap().remove("m2");
        fw.sweep();
        assert!(fw.list("m1").is_empty() && fw.list("m2").is_empty());
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(round_trip(&a.host_addr, b"x").await.is_err());
        assert!(round_trip(&b.host_addr, b"x").await.is_err());
    }

    #[tokio::test]
    async fn refuses_unknown_machines_and_port_zero() {
        let fw = Forwards::new(Fake::default(), loopback());
        assert!(matches!(fw.open("nope", 3000).await, Err(VmdError::MachineNotFound)));
        assert!(matches!(fw.open("nope", 0).await, Err(VmdError::InvalidInput(_))));
    }

    #[tokio::test]
    async fn a_closed_guest_port_drops_the_client() {
        let fake = Fake::default();
        let addr = echo().await;
        fake.machines.lock().unwrap().insert("m1".into(), addr);
        let fw = Forwards::new(fake, loopback());
        // The fake routes guest port 1 to 127.0.0.1:1, where nothing listens.
        let info = fw.open("m1", 1).await.unwrap();
        assert!(round_trip(&info.host_addr, b"x").await.is_err());
    }

    #[test]
    fn netns_names_cannot_escape_run_netns() {
        let addr: SocketAddr = "172.16.0.2:80".parse().unwrap();
        assert!(connect_in_netns("../../proc/1/ns/net", addr).is_err());
        assert!(connect_in_netns("", addr).is_err());
    }
}
