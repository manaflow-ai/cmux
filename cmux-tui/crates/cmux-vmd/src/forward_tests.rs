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
        Ok(Upstream::Direct(SocketAddr::new(addr.ip(), if port == 1 { 1 } else { addr.port() })))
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
