//! The Mac's tab folders for `file` reads, asked of the daemon at most once a second.
//!
//! With Let iPhones Browse Folders off (and for every machine peer), a `file` read outside the
//! Chat Folders asked the daemon for `list-workspaces` and canonicalized every tab's folder, on
//! every read. A page of a few hundred images, scripts and fonts opened as many daemon
//! connections at once, each serializing the whole tree, and a reply slower than 5 s read as "no
//! tab folders": the read was refused `forbidden`. Reads now share one answer: the first read
//! asks, the reads that come while it waits take its answer, and an answer serves further reads
//! for [`TTL`] counted from when it was asked. A failed answer is never kept.
//!
//! Access is never wider than one daemon answer at most [`TTL`] old, for a read that starts in
//! that time: a tab closed or moved shares its old folder with a read for at most that long (a
//! read that started just before the change streams the whole file anyway). Every other check
//! (the Chat Folders, the home folder and protected folders, the opened descriptor's real path)
//! runs per read as before.

use std::collections::HashMap;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use tokio::time::Instant;

use crate::services::Refusal;

/// How long one daemon answer serves further reads, from when it was asked.
pub const TTL: Duration = Duration::from_secs(1);

type Slot = Arc<tokio::sync::Mutex<Option<(Instant, Arc<Vec<PathBuf>>)>>>;

/// Answers per daemon socket; one in flight per socket.
#[derive(Default)]
pub struct Shared {
    slots: Mutex<HashMap<PathBuf, Slot>>,
}

impl Shared {
    /// The answer for `socket` asked at most `ttl` ago, else `ask(socket)`'s, kept when it is
    /// `Ok`. Reads that come while one asks wait for its answer and take it.
    pub async fn get<F, Fut>(
        &self,
        socket: &Path,
        ttl: Duration,
        ask: F,
    ) -> Result<Arc<Vec<PathBuf>>, Refusal>
    where
        F: FnOnce(PathBuf) -> Fut,
        Fut: Future<Output = Result<Vec<PathBuf>, Refusal>>,
    {
        let slot = {
            let mut slots = self.slots.lock().unwrap_or_else(|e| e.into_inner());
            Arc::clone(slots.entry(socket.to_path_buf()).or_default())
        };
        let mut held = slot.lock().await;
        if let Some((asked, folders)) = held.as_ref()
            && asked.elapsed() < ttl
        {
            return Ok(Arc::clone(folders));
        }
        // Stamped before asking: the answer is never taken for newer than it is.
        let asked = Instant::now();
        *held = None;
        let folders = Arc::new(ask(socket.to_path_buf()).await?);
        *held = Some((asked, Arc::clone(&folders)));
        Ok(folders)
    }
}

/// The tab folders of the daemon at `socket` for a `file` read ([`TTL`], module docs).
pub async fn for_file_read(socket: PathBuf) -> Result<Vec<PathBuf>, Refusal> {
    static SHARED: OnceLock<Shared> = OnceLock::new();
    let shared = SHARED.get_or_init(Shared::default);
    let folders = shared.get(&socket, TTL, crate::services::daemon_folders_at).await?;
    Ok(folders.as_ref().clone())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    type Answer = std::pin::Pin<Box<dyn Future<Output = Result<Vec<PathBuf>, Refusal>> + Send>>;

    fn counted(
        asks: &Arc<AtomicUsize>,
        answer: Result<Vec<PathBuf>, Refusal>,
    ) -> impl FnOnce(PathBuf) -> Answer {
        let asks = Arc::clone(asks);
        move |_| {
            Box::pin(async move {
                asks.fetch_add(1, Ordering::SeqCst);
                // A daemon that takes a while: every read below arrives while it is asked.
                tokio::time::sleep(Duration::from_millis(50)).await;
                answer
            })
        }
    }

    #[tokio::test]
    async fn three_hundred_reads_at_once_ask_the_daemon_once() {
        let shared = Arc::new(Shared::default());
        let asks = Arc::new(AtomicUsize::new(0));
        let mut reads = tokio::task::JoinSet::new();
        for _ in 0..300 {
            let (shared, asks) = (Arc::clone(&shared), Arc::clone(&asks));
            reads.spawn(async move {
                shared.get(Path::new("/d.sock"), TTL, counted(&asks, Ok(vec![PathBuf::from("/w")]))).await
            });
        }
        while let Some(read) = reads.join_next().await {
            assert_eq!(read.unwrap().unwrap().as_ref(), &vec![PathBuf::from("/w")]);
        }
        assert_eq!(asks.load(Ordering::SeqCst), 1);
    }

    #[tokio::test(start_paused = true)]
    async fn an_answer_older_than_the_ttl_is_asked_again() {
        let shared = Shared::default();
        let asks = Arc::new(AtomicUsize::new(0));
        let socket = Path::new("/d.sock");
        shared.get(socket, TTL, counted(&asks, Ok(vec![PathBuf::from("/old")]))).await.unwrap();
        // Counted from when it was asked (50 ms before it came back), not from its arrival.
        tokio::time::advance(TTL - Duration::from_millis(50)).await;
        let next = shared.get(socket, TTL, counted(&asks, Ok(vec![PathBuf::from("/new")]))).await.unwrap();
        assert_eq!(next.as_ref(), &vec![PathBuf::from("/new")]);
        assert_eq!(asks.load(Ordering::SeqCst), 2);
        // Within the TTL of the new answer: kept.
        tokio::time::advance(Duration::from_millis(100)).await;
        let kept = shared.get(socket, TTL, counted(&asks, Ok(vec![PathBuf::from("/x")]))).await.unwrap();
        assert_eq!(kept.as_ref(), &vec![PathBuf::from("/new")]);
        assert_eq!(asks.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn a_failed_answer_is_not_kept() {
        let shared = Shared::default();
        let asks = Arc::new(AtomicUsize::new(0));
        let socket = Path::new("/d.sock");
        let failed = shared.get(socket, TTL, counted(&asks, Err(Refusal::new("unavailable", "down")))).await;
        assert_eq!(failed.unwrap_err().code, "unavailable");
        let next = shared.get(socket, TTL, counted(&asks, Ok(vec![PathBuf::from("/w")]))).await.unwrap();
        assert_eq!(next.as_ref(), &vec![PathBuf::from("/w")]);
        assert_eq!(asks.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn each_daemon_socket_has_its_own_answer() {
        let shared = Shared::default();
        let asks = Arc::new(AtomicUsize::new(0));
        let a = shared
            .get(Path::new("/a.sock"), TTL, counted(&asks, Ok(vec![PathBuf::from("/a")])))
            .await
            .unwrap();
        let b = shared
            .get(Path::new("/b.sock"), TTL, counted(&asks, Ok(vec![PathBuf::from("/b")])))
            .await
            .unwrap();
        assert_eq!((a.as_ref(), b.as_ref()), (&vec![PathBuf::from("/a")], &vec![PathBuf::from("/b")]));
        assert_eq!(asks.load(Ordering::SeqCst), 2);
    }

    /// The real path: a daemon on a socket answers `list-workspaces`; 100 reads at once
    /// connect once, and get its tab folders.
    #[tokio::test]
    async fn reads_share_one_daemon_connection() {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        let dir = tempfile::tempdir().unwrap();
        let tab = dir.path().join("tab");
        std::fs::create_dir(&tab).unwrap();
        let socket = dir.path().join("d.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let connections = Arc::new(AtomicUsize::new(0));
        let counted = Arc::clone(&connections);
        let cwd = tab.to_str().unwrap().to_owned();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                counted.fetch_add(1, Ordering::SeqCst);
                let cwd = cwd.clone();
                tokio::spawn(async move {
                    let (read, mut write) = stream.into_split();
                    let mut line = String::new();
                    BufReader::new(read).read_line(&mut line).await.unwrap();
                    let request: serde_json::Value = serde_json::from_str(&line).unwrap();
                    tokio::time::sleep(Duration::from_millis(50)).await;
                    let reply = serde_json::json!({"id": request["id"], "data": {"workspaces": [
                        {"screens": [{"panes": [{"tabs": [{"cwd": cwd}]}]}]}
                    ]}});
                    write.write_all(format!("{reply}\n").as_bytes()).await.unwrap();
                });
            }
        });
        let mut reads = tokio::task::JoinSet::new();
        for _ in 0..100 {
            reads.spawn(for_file_read(socket.clone()));
        }
        let expected = vec![std::fs::canonicalize(&tab).unwrap()];
        while let Some(read) = reads.join_next().await {
            assert_eq!(read.unwrap().unwrap(), expected);
        }
        assert_eq!(connections.load(Ordering::SeqCst), 1);
    }
}
