//! Where the Chief's conversation owner listens, as the app says it once it is connected.
//!
//! hostd is started with the folder of the app's own daemon socket and the Chief owner's session
//! name, and works the owner's socket out as `<folder>/<session>.sock` (`config::chief_socket`).
//! That is a guess: each cmux-tui session picks its own socket folder, and one whose path under
//! `$TMPDIR` is too long for a Unix socket goes to `/tmp` instead (cmux-tui `socket_path.rs`).
//! With the app daemon in `/tmp` and the shorter Chief session under `$TMPDIR`, the guess names
//! a socket that is not there, and a hostd started before the app connected to the owner (so
//! with no `CMUX_MOBILE_CHIEF_SOCKET`) refused every Chief channel for as long as it ran.
//!
//! The app is the one party that knows the socket: it says so over stdin, at start and on every
//! change (`{"type":"chief","socket":"<path>"}`, `"socket":null` while it is not connected yet).
//! Nothing here looks for the socket anywhere else: the path is the app's word or the one hostd
//! was started with, as before.
//!
//! An app that never sends the line (an older app, a hostd started by hand) is as before: the
//! socket hostd was started with, dialed at once.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::Duration;

use tokio::sync::watch;

/// How long a Chief channel waits for the app to name the owner's socket, when the app said it
/// is not connected yet and the socket hostd was started with is not there.
pub const WAIT: Duration = Duration::from_secs(15);

/// The app's latest word about the owner's socket.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
enum Word {
    /// No `chief` line yet.
    #[default]
    Unsaid,
    /// The app is not connected to the owner yet; it says where once it is.
    Pending,
    /// The owner listens here.
    Known(PathBuf),
}

/// The owner's place as the app tells it.
#[derive(Debug)]
pub struct Place {
    word: watch::Sender<Word>,
}

impl Default for Place {
    fn default() -> Self {
        Self { word: watch::channel(Word::Unsaid).0 }
    }
}

impl Place {
    /// One `chief` line: the owner's socket, or `None` while the app is not connected to it.
    pub fn set(&self, socket: Option<PathBuf>) {
        self.word.send_replace(socket.map_or(Word::Pending, Word::Known));
    }

    /// The socket the app named, when it named one.
    pub fn told(&self) -> Option<PathBuf> {
        match &*self.word.borrow() {
            Word::Known(path) => Some(path.clone()),
            Word::Unsaid | Word::Pending => None,
        }
    }

    /// The socket to dial for the owner. The app's word when it named one. Else `configured`
    /// (what hostd was started with): at once when the app never spoke or the socket is there;
    /// when the app said "not connected yet" and it is not there, after the app names one, or
    /// after `wait` (the dial then fails as it did before).
    pub async fn socket(&self, configured: &Path, wait: Duration) -> PathBuf {
        let mut word = self.word.subscribe();
        let now = word.borrow_and_update().clone();
        match now {
            Word::Known(path) => return path,
            Word::Unsaid => return configured.to_path_buf(),
            Word::Pending => {}
        }
        if tokio::fs::symlink_metadata(configured).await.is_ok() {
            return configured.to_path_buf();
        }
        let named = word.wait_for(|word| matches!(word, Word::Known(_)));
        match tokio::time::timeout(wait, named).await {
            Ok(Ok(word)) => match &*word {
                Word::Known(path) => path.clone(),
                Word::Unsaid | Word::Pending => configured.to_path_buf(),
            },
            Ok(Err(_)) | Err(_) => configured.to_path_buf(),
        }
    }
}

static PLACE: OnceLock<Place> = OnceLock::new();

fn place() -> &'static Place {
    PLACE.get_or_init(Place::default)
}

/// The app's `chief` line.
pub fn set(socket: Option<PathBuf>) {
    // Local log only: which socket Chief's channels dial from now on.
    match &socket {
        Some(path) => tracing::info!(socket = %path.display(), "chief: the app named the owner's socket"),
        None => tracing::info!("chief: the app is not connected to the owner; waiting for its socket"),
    }
    place().set(socket);
}

/// The socket the app named for the owner, when it named one.
pub fn told() -> Option<PathBuf> {
    place().told()
}

/// The owner's socket for a channel that opens now ([`Place::socket`], waiting at most [`WAIT`]).
pub async fn socket(configured: &Path) -> PathBuf {
    place().socket(configured, WAIT).await
}

#[cfg(test)]
#[path = "chief_place_tests.rs"]
mod tests;
