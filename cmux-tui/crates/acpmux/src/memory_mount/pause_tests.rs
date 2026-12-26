//! The daemon's memory loop across a VM pause: the store holds its `/watch` for 25 s, and an answer
//! that reaches a frozen machine wakes it.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};

use super::client::Client;
use super::engine::Engine;
use super::*;

/// The file a call to `/file/NAME` names.
fn named(head: &str) -> String {
    let path = head.split_whitespace().nth(1).unwrap();
    path.rsplit('/').next().unwrap().to_owned()
}

/// The version of the last of `files`.
fn version(files: &[(String, Vec<u8>)]) -> usize {
    let (last, _) = files.last().unwrap();
    files.iter().filter(|(name, _)| name == last).count()
}

/// A store, empty at first. No `/watch` is ever answered.
#[derive(Clone, Default)]
struct Store {
    /// Connections open at the store.
    open: Arc<AtomicUsize>,
    /// `/watch` calls it took.
    watches: Arc<AtomicUsize>,
    /// Uploads it took.
    puts: Arc<AtomicUsize>,
    /// What it took, in order. A note's versions count from 1.
    files: Arc<std::sync::Mutex<Vec<(String, Vec<u8>)>>>,
    /// The first call whose head holds this text is taken and answered only once `release` is told.
    slow: &'static str,
    release: Arc<tokio::sync::Notify>,
    slowed: Arc<AtomicUsize>,
    /// It refuses every tree.
    refuses: bool,
    refused: Arc<AtomicUsize>,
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
                let head = String::from_utf8_lossy(&asked[..end]).to_lowercase();
                let length = head
                    .lines()
                    .find_map(|line| line.strip_prefix("content-length: "))
                    .map_or(0, |n| n.trim().parse::<usize>().unwrap());
                if asked.len() < end + 4 + length {
                    break;
                }
                let body = asked.drain(..end + 4 + length).skip(end + 4).collect::<Vec<u8>>();
                if head.contains("/watch") {
                    self.watches.fetch_add(1, Ordering::SeqCst);
                    continue;
                }
                let slow = !self.slow.is_empty() && head.contains(self.slow);
                let slow = slow && self.slowed.fetch_add(1, Ordering::SeqCst) == 0;
                let (status, answer) = if head.starts_with("put") {
                    self.puts.fetch_add(1, Ordering::SeqCst);
                    let mut files = self.files.lock().unwrap();
                    files.push((named(&head), body));
                    let version = version(&files);
                    ("200 OK", serde_json::json!({ "version": version }).to_string().into_bytes())
                } else if self.refuses {
                    self.refused.fetch_add(1, Ordering::SeqCst);
                    ("403 Forbidden", br#"{"code":"memory.forbidden"}"#.to_vec())
                } else if head.contains("/batch") {
                    ("404 Not Found", b"{}".to_vec())
                } else if head.contains("/file/") {
                    ("200 OK", {
                        let files = self.files.lock().unwrap();
                        files.iter().rfind(|(name, _)| *name == named(&head)).unwrap().1.clone()
                    })
                } else {
                    ("200 OK", self.tree(&head))
                };
                let head = format!("HTTP/1.1 {status}\r\ncontent-length: {}\r\n\r\n", answer.len());
                if slow {
                    tokio::select! {
                        () = self.release.notified() => {}
                        gone = stream.read(&mut buf) => return gone.map(|_| ()),
                    }
                }
                stream.write_all(head.as_bytes()).await?;
                stream.write_all(&answer).await?;
            }
            match stream.read(&mut buf).await? {
                0 => return Ok(()),
                n => asked.extend_from_slice(&buf[..n]),
            }
        }
    }

    /// What came after `since`, which `head` names.
    fn tree(&self, head: &str) -> Vec<u8> {
        let since = head.split_once("since=").unwrap().1;
        let since: usize = since.split_whitespace().next().unwrap().parse().unwrap();
        let files = self.files.lock().unwrap();
        let entry = |(at, (path, bytes)): (usize, &(String, Vec<u8>))| {
            serde_json::json!({
                "path": path, "version": version(&files[..=at]), "seq": at + 1, "size": bytes.len(),
                "sha256": sha256_hex(bytes),
            })
        };
        let entries: Vec<_> = files.iter().enumerate().skip(since).map(entry).collect();
        serde_json::json!({ "seq": files.len(), "entries": entries }).to_string().into_bytes()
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

/// The daemon's loop over a store: its folder, and the two ends to stop it by.
struct Loop {
    dir: std::path::PathBuf,
    state: std::path::PathBuf,
    _root: tempfile::TempDir,
    shutdown: Arc<tokio::sync::Notify>,
    running: tokio::task::JoinHandle<()>,
}

impl Loop {
    async fn over(store: &Store, notes: &[(&str, &[u8])]) -> Self {
        let client = Client::new(store.serve().await, "cmm_test".into()).unwrap();
        let root = tempfile::tempdir().unwrap();
        let shutdown = Arc::new(tokio::sync::Notify::new());
        let engine = Engine::new(client, Scope::Team, root.path(), "vm".into()).unwrap();
        let dir = engine.dir().to_path_buf();
        for (name, bytes) in notes {
            std::fs::write(dir.join(name), bytes).unwrap();
        }
        let stop = shutdown.clone();
        let running = tokio::spawn(async move { engine.run(&stop).await });
        let state = super::state_dir(root.path(), Scope::Team);
        Self { dir, state, _root: root, shutdown, running }
    }

    /// The folder's notes, by name.
    fn notes(&self) -> Vec<(String, Vec<u8>)> {
        let mut notes: Vec<_> = std::fs::read_dir(&self.dir)
            .unwrap()
            .map(|entry| entry.unwrap())
            .map(|entry| {
                (entry.file_name().into_string().unwrap(), std::fs::read(entry.path()).unwrap())
            })
            .collect();
        notes.sort();
        notes
    }

    /// Whether the state on disk names `sha`: what the next start of the daemon would read.
    fn saved(&self, sha: &str) -> bool {
        ["state.json", "state.log"].iter().any(|name| {
            std::fs::read_to_string(self.state.join(name)).is_ok_and(|s| s.contains(sha))
        })
    }

    async fn stop(self) {
        self.shutdown.notify_one();
        tokio::time::timeout(Duration::from_secs(2), self.running).await.unwrap().unwrap();
    }
}

fn note(name: &str, bytes: &[u8]) -> (String, Vec<u8>) {
    (name.to_owned(), bytes.to_vec())
}

/// The machine is about to pause while the store holds an upload. The upload ends, nothing else is
/// sent, and the note the agent then changes is no conflict.
#[test]
fn a_pause_lets_an_upload_end_and_sends_no_other() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_pause_lets_an_upload_end_and_sends_no_other",
        a_pause_lets_an_upload_end_and_sends_no_other_body,
    );
}

async fn a_pause_lets_an_upload_end_and_sends_no_other_body() {
    let store = Store { slow: "put ", ..Store::default() };
    let sync = Loop::over(&store, &[("a.md", b"first"), ("b.md", b"second")]).await;
    let puts = || store.puts.load(Ordering::SeqCst);
    store.until("the upload", |_, _| puts() == 1).await;

    crate::pause_quiet::enter();
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(store.open.load(Ordering::SeqCst), 1, "the upload was cut");
    store.release.notify_one();
    store.until("the upload is answered", |open, _| open == 0).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!((puts(), store.open.load(Ordering::SeqCst)), (1, 0), "asked before the pause");
    assert!(sync.saved(&sha256_hex(b"first")), "the upload is not in the state on disk");
    std::fs::write(sync.dir.join("a.md"), b"first, and more").unwrap();

    crate::pause_quiet::end_for_test();
    store.until("the machine is back", |_, watches| watches >= 1).await;
    let sent = [note("a.md", b"first"), note("a.md", b"first, and more"), note("b.md", b"second")];
    assert_eq!(*store.files.lock().unwrap(), sent, "each change sent once");
    assert_eq!(sync.notes(), sent[1..], "no conflict copy beside them");
    sync.stop().await;
}

/// The machine is about to pause while a note comes in: none of it lands, and all of it does when
/// the machine is back.
#[test]
fn a_pause_cuts_a_download_and_it_comes_whole_after() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_pause_cuts_a_download_and_it_comes_whole_after",
        a_pause_cuts_a_download_and_it_comes_whole_after_body,
    );
}

async fn a_pause_cuts_a_download_and_it_comes_whole_after_body() {
    let store = Store { slow: "/file/b.md", ..Store::default() };
    let there = [note("a.md", b"first"), note("b.md", b"second")];
    store.files.lock().unwrap().extend(there.clone());
    let sync = Loop::over(&store, &[]).await;
    let slowed = store.slowed.clone();
    store.until("the download", |_, _| slowed.load(Ordering::SeqCst) == 1).await;

    crate::pause_quiet::enter();
    store.until("the machine is about to pause", |open, _| open == 0).await;
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(store.open.load(Ordering::SeqCst), 0, "asked again before the pause");
    for (name, bytes) in sync.notes() {
        assert!(there.contains(&(name.clone(), bytes)), "{name} is not whole");
        assert_ne!(name, "b.md", "it never came");
    }
    assert_eq!(sync.notes().len() == 1, sync.saved(&sha256_hex(b"first")), "note and state differ");

    crate::pause_quiet::end_for_test();
    store.until("the machine is back", |_, watches| watches >= 1).await;
    assert_eq!(sync.notes(), there);
    assert_eq!(store.puts.load(Ordering::SeqCst), 0, "sent back what it got");
    sync.stop().await;
}

/// A store that refuses this machine is asked again after 1 s, 2 s, 4 s and so on: not while the
/// machine is about to pause, and no connection of the last ask stays open.
#[test]
fn a_refused_sync_asks_nothing_during_a_pause() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_refused_sync_asks_nothing_during_a_pause",
        a_refused_sync_asks_nothing_during_a_pause_body,
    );
}

async fn a_refused_sync_asks_nothing_during_a_pause_body() {
    let store = Store { refuses: true, ..Store::default() };
    let sync = Loop::over(&store, &[]).await;
    let refused = || store.refused.load(Ordering::SeqCst);
    store.until("the first ask", |_, _| refused() == 1).await;

    crate::pause_quiet::enter();
    store.until("the machine is about to pause", |open, _| open == 0).await;
    // The next ask is due 1 s after the first.
    tokio::time::sleep(Duration::from_millis(1_500)).await;
    assert_eq!((refused(), store.open.load(Ordering::SeqCst)), (1, 0), "asked before the pause");

    crate::pause_quiet::end_for_test();
    store.until("the machine is back", |_, _| refused() == 2).await;
    sync.stop().await;
}

/// The log says an upload was open over a pause, and only then.
#[tokio::test(start_paused = true)]
async fn an_upload_open_over_a_pause_is_noticed() {
    let slow = tokio::time::sleep(Duration::from_secs(50));
    assert!(!super::pause::over_a_pause(slow).await.1, "a slow upload is no pause");

    let (done, answer) = tokio::sync::oneshot::channel::<()>();
    let upload = tokio::spawn(super::pause::over_a_pause(answer));
    tokio::time::sleep(Duration::from_millis(2_500)).await;
    // The clock jumps, as it does over a pause.
    tokio::time::advance(Duration::from_secs(600)).await;
    done.send(()).unwrap();
    assert!(upload.await.unwrap().1, "the pause went unnoticed");
}
