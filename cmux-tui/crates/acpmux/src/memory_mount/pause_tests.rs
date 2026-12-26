//! The daemon's memory loop across a VM pause: the store holds its `/watch` for 25 s, and an answer
//! that reaches a frozen machine wakes it.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use super::client::Client;
use super::engine::Engine;
use super::*;

/// A store with nothing in it: every tree is empty, and no `/watch` is ever answered.
#[derive(Clone, Default)]
struct Store {
    /// Connections open at the store.
    open: Arc<AtomicUsize>,
    /// `/watch` calls it took.
    watches: Arc<AtomicUsize>,
}

impl Store {
    async fn serve(&self) -> String {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
        let store = self.clone();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let store = store.clone();
                tokio::spawn(async move {
                    store.open.fetch_add(1, Ordering::SeqCst);
                    let _ = store.answer(stream).await;
                    store.open.fetch_sub(1, Ordering::SeqCst);
                });
            }
        });
        origin
    }

    /// Reads one connection's calls until its client closes it.
    async fn answer(&self, mut stream: tokio::net::TcpStream) -> std::io::Result<()> {
        let mut asked = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            while let Some(end) = asked.windows(4).position(|at| at == b"\r\n\r\n") {
                let call: Vec<u8> = asked.drain(..end + 4).collect();
                if String::from_utf8_lossy(&call).contains("/watch") {
                    self.watches.fetch_add(1, Ordering::SeqCst);
                    continue;
                }
                let tree = br#"{"seq":0,"entries":[]}"#;
                let head = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n",
                    tree.len()
                );
                stream.write_all(head.as_bytes()).await?;
                stream.write_all(tree).await?;
            }
            match stream.read(&mut buf).await? {
                0 => return Ok(()),
                n => asked.extend_from_slice(&buf[..n]),
            }
        }
    }

    async fn until(&self, what: &str, done: impl Fn(usize, usize) -> bool) {
        let now = || (self.open.load(Ordering::SeqCst), self.watches.load(Ordering::SeqCst));
        for _ in 0..200 {
            let (open, watches) = now();
            if done(open, watches) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let (open, watches) = now();
        panic!("{what}: not within 2 s ({open} connections open, {watches} watches)");
    }
}

#[test]
fn a_pause_leaves_no_memory_watch_open() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_pause_leaves_no_memory_watch_open",
        a_pause_leaves_no_memory_watch_open_body,
    );
}

async fn a_pause_leaves_no_memory_watch_open_body() {
    let store = Store::default();
    let client = Client::new(store.serve().await, "cmm_test".into()).unwrap();
    let root = tempfile::tempdir().unwrap();
    let shutdown = Arc::new(tokio::sync::Notify::new());
    let engine = Engine::new(client, Scope::Team, root.path(), "vm".into()).unwrap();
    let stop = shutdown.clone();
    let running = tokio::spawn(async move { engine.run(&stop).await });
    store.until("the loop waits for a remote change", |_, watches| watches == 1).await;

    crate::pause_quiet::enter();
    store.until("the machine is about to pause", |open, _| open == 0).await;
    // Still quiet: nothing is asked again before the machine is back.
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(store.watches.load(Ordering::SeqCst), 1, "asked again before the pause");
    assert_eq!(store.open.load(Ordering::SeqCst), 0, "a connection opened before the pause");

    crate::pause_quiet::end_for_test();
    store.until("the machine is back", |_, watches| watches == 2).await;
    shutdown.notify_one();
    tokio::time::timeout(Duration::from_secs(2), running).await.unwrap().unwrap();
}
