use super::*;
use std::sync::Arc;
use tokio::net::{UnixListener, UnixStream};

/// The two folders of pair run V9 (aws-m4pro-8, 2026-12-14): the app daemon's socket fell back
/// to `/tmp/cmux-tui-<uid>-<id>/`, the Chief owner's stayed under `$TMPDIR/cmux-tui-<uid>-<id>/`.
struct Folders {
    _root: tempfile::TempDir,
    /// `<the app daemon's folder>/cmux-chief-1a2b3c4d.sock`: what hostd works out. Nothing there.
    guessed: PathBuf,
    /// Where the owner binds.
    owner: PathBuf,
}

fn folders() -> Folders {
    let root = tempfile::tempdir().unwrap();
    let daemon = root.path().join("tmp");
    let runtime = root.path().join("T");
    std::fs::create_dir_all(&daemon).unwrap();
    std::fs::create_dir_all(&runtime).unwrap();
    Folders {
        guessed: daemon.join("cmux-chief-1a2b3c4d.sock"),
        owner: runtime.join("cmux-chief-1a2b3c4d.sock"),
        _root: root,
    }
}

/// The owner connects after hostd started: hostd ends with the owner's socket, and a Chief
/// channel that opened meanwhile reaches the owner instead of "No such file or directory".
#[tokio::test(start_paused = true)]
async fn an_owner_the_app_reaches_after_hostd_started_is_dialed_where_it_binds() {
    let folders = folders();
    let place = Arc::new(Place::default());
    // hostd started first: the app is not connected to the owner yet.
    place.set(None);
    let waiting = {
        let (place, guessed) = (Arc::clone(&place), folders.guessed.clone());
        tokio::spawn(async move { place.socket(&guessed, WAIT).await })
    };
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert!(!waiting.is_finished(), "the channel waits for the app's word, it is not refused");

    let listener = UnixListener::bind(&folders.owner).unwrap();
    place.set(Some(folders.owner.clone()));

    let dialed = waiting.await.unwrap();
    assert_eq!(dialed, folders.owner);
    let accepted = tokio::spawn(async move { listener.accept().await.is_ok() });
    assert!(UnixStream::connect(&dialed).await.is_ok(), "the Chief channel opens");
    assert!(accepted.await.unwrap());
    // And every channel after it, with no wait.
    assert_eq!(place.socket(&folders.guessed, Duration::ZERO).await, folders.owner);
    assert_eq!(place.told(), Some(folders.owner.clone()));
}

/// The owner known first, in the folder hostd works out (every install whose two sockets share
/// a folder): the socket hostd was started with, at once.
#[tokio::test(start_paused = true)]
async fn an_owner_in_the_folder_hostd_was_started_with_is_dialed_at_once() {
    let folders = folders();
    let _listener = UnixListener::bind(&folders.guessed).unwrap();
    let place = Place::default();
    let began = tokio::time::Instant::now();
    // No word from the app (an older app, a hostd started by hand).
    assert_eq!(place.socket(&folders.guessed, WAIT).await, folders.guessed);
    // The app not connected yet, the socket there already.
    place.set(None);
    assert_eq!(place.socket(&folders.guessed, WAIT).await, folders.guessed);
    assert_eq!(began.elapsed(), Duration::ZERO, "nothing waited");
}

/// An app that never speaks leaves hostd as it was: the socket it was started with, at once,
/// there or not.
#[tokio::test(start_paused = true)]
async fn an_app_that_never_speaks_is_as_before() {
    let folders = folders();
    let place = Place::default();
    let began = tokio::time::Instant::now();
    assert_eq!(place.socket(&folders.guessed, WAIT).await, folders.guessed);
    assert_eq!(began.elapsed(), Duration::ZERO);
    assert_eq!(place.told(), None);
}

/// The app never names a socket: the channel waits its bound, then dials the socket hostd was
/// started with (and is refused `unavailable` there, as before).
#[tokio::test(start_paused = true)]
async fn an_owner_never_named_is_given_up_after_the_wait() {
    let folders = folders();
    let place = Place::default();
    place.set(None);
    let began = tokio::time::Instant::now();
    assert_eq!(place.socket(&folders.guessed, WAIT).await, folders.guessed);
    assert_eq!(began.elapsed(), WAIT);
}

/// The owner restarted somewhere else, or the app lost it: the latest word wins.
#[tokio::test(start_paused = true)]
async fn the_latest_word_wins() {
    let folders = folders();
    let place = Place::default();
    place.set(Some(folders.owner.clone()));
    let moved = folders.owner.with_file_name("cmux-chief-moved.sock");
    place.set(Some(moved.clone()));
    assert_eq!(place.socket(&folders.guessed, WAIT).await, moved);
    // Lost: the app says where again once it is connected; meanwhile nothing is named.
    place.set(None);
    assert_eq!(place.told(), None);
}
