//! A cold Mac (T16): the app starts hostd before its own cmux-tui daemon answers, so phones see
//! this Mac online while the daemon still starts or restores its workspaces (seconds after a
//! reboot, minutes for a large session), instead of "offline" until it is done. The app says how
//! its daemon is over stdin (`{"type":"daemon","state":"starting"|"restoring"|"ready",
//! "waited_ms":N}`), and a phone's `daemon` channel for the app's own session waits here until
//! the daemon is ready, telling the phone each change as a daemon event line:
//!
//! `{"event":"mac-starting","state":"starting"|"restoring","waited_ms":N}`
//!
//! The phone shows "Starting cmux on <Mac>…" for it and keeps waiting instead of failing its
//! list after its own deadline; an older phone reads an unknown event and ignores it. The
//! channel opens on the daemon once the app says `ready`. A daemon that stops making progress
//! for [`STALL`] (no new line from the app) is refused `unavailable`, as a missing socket was.
//!
//! An app that never sends the line (an older app, a hostd started by hand) is `ready` from the
//! start: nothing waits, as before.

use std::sync::OnceLock;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use tokio::sync::watch;

use crate::services::Refusal;

/// How long a phone's channel waits with no word from the app about its daemon. The app sends
/// a `restoring` line every 5 s while the daemon restores (`server ensure --restore-progress`),
/// so this is a stall bound, as cmux-tui's own `RESTORE_DEADLINE` is.
pub const STALL: Duration = Duration::from_secs(120);

/// The daemon's state as the app sees it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    /// The app is connecting to its daemon for the first time (it may be starting it).
    Starting,
    /// The daemon runs and restores its session: requests wait until it is done.
    Restoring,
    /// Connected: requests go straight through.
    #[default]
    Ready,
}

/// One `daemon` line from the app.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct Readiness {
    pub state: State,
    /// How long the app has waited for the daemon so far (ms), when it knows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub waited_ms: Option<u64>,
}

impl Readiness {
    pub fn is_ready(&self) -> bool {
        self.state == State::Ready
    }

    /// The event line a waiting phone channel gets for this state (ends with a newline).
    pub fn event_line(&self) -> Vec<u8> {
        let mut line = serde_json::to_vec(&serde_json::json!({
            "event": "mac-starting",
            "state": self.state,
            "waited_ms": self.waited_ms,
        }))
        .unwrap_or_default();
        line.push(b'\n');
        line
    }
}

static READINESS: OnceLock<watch::Sender<Readiness>> = OnceLock::new();

fn sender() -> &'static watch::Sender<Readiness> {
    READINESS.get_or_init(|| watch::channel(Readiness::default()).0)
}

/// The app's latest `daemon` line.
pub fn set(readiness: Readiness) {
    sender().send_replace(readiness);
}

/// Follows the app's `daemon` lines.
pub fn subscribe() -> watch::Receiver<Readiness> {
    sender().subscribe()
}

/// Waits, with no bound, until the app says its daemon is ready (at once when it never said
/// otherwise): for what lives beside the daemon's socket, whose folder a cold daemon makes.
pub async fn ready() {
    ready_on(subscribe()).await;
}

async fn ready_on(mut readiness: watch::Receiver<Readiness>) {
    let _ = readiness.wait_for(Readiness::is_ready).await;
}

/// Waits until the daemon is ready. Each state the app reports meanwhile goes to `tell` (the
/// phone's channel) once; `tell` failing (the phone closed the channel) ends the wait. A wait
/// with no new word from the app for `stall` is refused `unavailable`.
pub async fn wait_ready<F, Fut>(
    readiness: &mut watch::Receiver<Readiness>,
    stall: Duration,
    mut tell: F,
) -> Result<(), Refusal>
where
    F: FnMut(Readiness) -> Fut,
    Fut: std::future::Future<Output = bool>,
{
    loop {
        let now = *readiness.borrow_and_update();
        if now.is_ready() {
            return Ok(());
        }
        if !tell(now).await {
            return Err(Refusal::new("closed", "the phone closed the channel while the Mac started"));
        }
        match tokio::time::timeout(stall, readiness.changed()).await {
            Ok(Ok(())) => continue,
            // The app is gone (hostd exits with it) or quiet past the stall bound.
            Ok(Err(_)) | Err(_) => {
                return Err(Refusal::new(
                    "unavailable",
                    "cmux on this Mac is still starting; try again in a moment",
                ));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    fn told() -> (Arc<Mutex<Vec<Readiness>>>, impl FnMut(Readiness) -> std::future::Ready<bool>) {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = Arc::clone(&seen);
        (seen, move |r| {
            log.lock().unwrap().push(r);
            std::future::ready(true)
        })
    }

    #[test]
    fn parses_the_apps_line_and_defaults_to_ready() {
        let line: Readiness = serde_json::from_str(r#"{"state":"restoring","waited_ms":5000}"#).unwrap();
        assert_eq!(line, Readiness { state: State::Restoring, waited_ms: Some(5000) });
        let line: Readiness = serde_json::from_str(r#"{"state":"starting"}"#).unwrap();
        assert_eq!(line, Readiness { state: State::Starting, waited_ms: None });
        // No line at all (an older app, a hostd run by hand): ready, nothing waits.
        assert!(Readiness::default().is_ready());
    }

    #[test]
    fn the_phone_gets_a_daemon_event_line() {
        let line = Readiness { state: State::Restoring, waited_ms: Some(1200) }.event_line();
        assert_eq!(line.last(), Some(&b'\n'));
        let value: serde_json::Value = serde_json::from_slice(&line).unwrap();
        assert_eq!(value["event"], "mac-starting");
        assert_eq!(value["state"], "restoring");
        assert_eq!(value["waited_ms"], 1200);
    }

    #[tokio::test]
    async fn a_ready_daemon_waits_for_nothing_and_tells_nothing() {
        let (_tx, mut rx) = watch::channel(Readiness::default());
        let (seen, tell) = told();
        wait_ready(&mut rx, STALL, tell).await.unwrap();
        assert!(seen.lock().unwrap().is_empty());
    }

    /// The cold Mac: the channel waits through starting and restoring, tells the phone each,
    /// and opens once the app says ready.
    #[tokio::test]
    async fn a_starting_daemon_holds_the_channel_until_ready_and_says_each_step() {
        let (tx, mut rx) = watch::channel(Readiness { state: State::Starting, waited_ms: None });
        let (seen, tell) = told();
        let wait = tokio::spawn(async move { wait_ready(&mut rx, STALL, tell).await });
        tokio::task::yield_now().await;
        tx.send_replace(Readiness { state: State::Restoring, waited_ms: Some(5000) });
        tokio::task::yield_now().await;
        tx.send_replace(Readiness { state: State::Ready, waited_ms: None });
        wait.await.unwrap().unwrap();
        let seen = seen.lock().unwrap().clone();
        assert_eq!(seen.first().map(|r| r.state), Some(State::Starting));
        assert!(seen.iter().all(|r| !r.is_ready()), "ready is never told: the channel opens instead");
    }

    /// No word from the app for the stall bound (here 50 ms for [`STALL`]): refused, as a missing
    /// socket was, so the phone's list fails with a reason instead of waiting for ever.
    #[tokio::test]
    async fn a_daemon_that_stops_answering_is_refused_after_the_stall() {
        let (_tx, mut rx) = watch::channel(Readiness { state: State::Restoring, waited_ms: Some(0) });
        let (_seen, tell) = told();
        let refused = wait_ready(&mut rx, Duration::from_millis(50), tell).await.unwrap_err();
        assert_eq!(refused.code, "unavailable");
    }

    /// What lives beside the daemon's socket waits for the app's `ready` line (a test channel: the
    /// global is the app's, and other tests' channels read it).
    #[tokio::test]
    async fn ready_waits_for_the_apps_ready_line() {
        let (tx, rx) = watch::channel(Readiness { state: State::Starting, waited_ms: None });
        let waiting = tokio::spawn(ready_on(rx));
        tokio::task::yield_now().await;
        assert!(!waiting.is_finished());
        tx.send_replace(Readiness::default());
        tokio::time::timeout(Duration::from_secs(5), waiting).await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn a_phone_that_leaves_ends_the_wait() {
        let (_tx, mut rx) = watch::channel(Readiness { state: State::Starting, waited_ms: None });
        let refused = wait_ready(&mut rx, STALL, |_| std::future::ready(false)).await.unwrap_err();
        assert_eq!(refused.code, "closed");
    }
}
