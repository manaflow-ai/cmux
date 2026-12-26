//! What a relay registration does when its VM, which nobody has claimed yet, is about to pause: it closes every connection it
//! holds to the relay, waits until the relay's end is closed too, and stays unconnected until the
//! VM runs again.
//!
//! Any inbound packet wakes a paused VM. A connection left open brings one about 45 s after its
//! last traffic although the relay sends nothing: of the machines paused with one of ours open, 8
//! of 8 woke for each connection tried, and 1 of 7 with none open. One only dropped has the relay's
//! answer still to come.
//!
//! No client connects meanwhile: nobody knows an unclaimed machine, and its claim starts it. Any
//! other machine keeps its registration through the pause, since a client of it may still arrive.

use super::*;

/// How long the closes wait for the relay's end, all at once. The platform asks for the pause 350 ms
/// after its mark at the earliest and never waits for this; a relay that does not answer must not
/// make the pause, or acpmux's hold before it, longer than this.
#[cfg(not(test))]
pub(super) const PAUSE_CLOSE_WAIT: Duration = Duration::from_millis(300);
/// The tests' relay shares its cores with every other test: one that does answer must be heard. The
/// wait ends with the relay's close, so a test takes no longer for it.
#[cfg(test)]
pub(super) const PAUSE_CLOSE_WAIT: Duration = Duration::from_secs(5);
/// The registration comes back after this when no pause followed and the platform did not take its
/// mark away either (the provider refused the pause).
pub(super) const PARKED_HOLD: Duration = Duration::from_secs(10);

/// How often a closed registration looks at the clocks, for at most [`PARKED_HOLD`]: whoever woke the
/// VM waits for it to register.
const PARKED_LOOK: Duration = Duration::from_millis(250);
/// A gap between two looks, by either clock, past this is the VM having been frozen. The shortest
/// pause is longer; a process that merely stood still this long only registers early.
const FROZEN: Duration = Duration::from_secs(1);

/// Close `socket` and wait, at most [`PAUSE_CLOSE_WAIT`], until the relay has closed it too: the
/// controls it still sent.
pub(super) async fn close_confirmed(mut socket: RelaySocket) -> Vec<RelayControl> {
    let mut heard = Vec::new();
    let _ = tokio::time::timeout(PAUSE_CLOSE_WAIT, async {
        if socket.close(None).await.is_ok() {
            // Reads to the end of the connection, past the relay's own Close.
            while let Some(Ok(message)) = socket.next().await {
                if let Message::Text(text) = message
                    && let Ok(control) = serde_json::from_str(&text)
                {
                    heard.push(control);
                }
            }
        }
    })
    .await;
    heard
}

/// How [`parked`] ended.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Parked {
    /// The VM paused for longer than the circuits from before it live.
    Outlived,
    /// The VM ran again after a short pause, or none is coming.
    Again,
    Shutdown,
}

/// Waits, with no connection open, until the VM ran again or no pause came.
pub(super) async fn parked(
    wake: &mut relay_wake::ResumeWake,
    pausing: &mut mpsc::UnboundedReceiver<PauseWord>,
    circuits: &mut IncomingCircuitTasks,
    shutdown: &mut watch::Receiver<bool>,
) -> Parked {
    let mut clocks = ClockWatch::new(Instant::now(), wall_now());
    let mut until = Instant::now() + PARKED_HOLD;
    loop {
        tokio::select! {
            () = tokio::time::sleep(PARKED_LOOK) => {}
            () = wake.woken() => {}
            _ = circuits.join_next(), if !circuits.is_empty() => {}
            Some(word) = pausing.recv() => {
                let (PauseWord::Close(ack) | PauseWord::Quiet(ack)) = word else {
                    return Parked::Again;
                };
                // The next pause's mark, with nothing left to close.
                until = Instant::now() + PARKED_HOLD;
                let _ = ack.send(());
            }
            changed = shutdown.changed() => {
                if changed.is_err() || *shutdown.borrow() {
                    return Parked::Shutdown;
                }
            }
        }
        let look = clocks.look(Instant::now(), wall_now());
        if look.outlived_relay() {
            return Parked::Outlived;
        }
        if look.wall_ahead > FROZEN || look.mono_step > FROZEN || Instant::now() >= until {
            return Parked::Again;
        }
    }
}
