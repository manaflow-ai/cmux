//! A kept circuit whose far machine said it is pausing ([`PAUSING_NOTE`]) gets nothing from its
//! dialer: no keepalive ping, and no reopen when it ends. Freestyle resumes a paused VM on any
//! inbound packet, so the 9 min ping (cmux#65854) and the reopen after the relay's 10 min idle
//! close each woke the paused machine (hq#38778; 2026-11-29 a parked probe machine woken and
//! repaused 25 times in 20 min came back cold). Any other record from the far side clears it.

use std::sync::Arc;
use std::sync::Weak;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::link::{FrameLink, LinkError};
use tokio::sync::mpsc;

use super::{PAUSING_NOTE, PING, PONG, Role, Stats, record, start_dialer};

/// A link whose receives are what the test pushes and whose sends are counted by kind. While
/// `answers` is set, the far side answers each PING with a PONG, as a live machine does.
struct Scripted {
    incoming: tokio::sync::Mutex<mpsc::UnboundedReceiver<Option<Bytes>>>,
    echo: mpsc::UnboundedSender<Option<Bytes>>,
    answers: Arc<AtomicBool>,
    pings: Arc<AtomicUsize>,
    pongs: Arc<AtomicUsize>,
    notes: Arc<AtomicUsize>,
}

#[async_trait]
impl FrameLink for Scripted {
    fn description(&self) -> &str {
        "scripted"
    }
    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }
    async fn send(&self, frame: Bytes) -> Result<(), LinkError> {
        match frame.first() {
            Some(&PING) => {
                if self.answers.load(Ordering::SeqCst) {
                    let _ = self.echo.send(Some(record(PONG, 0, &[])));
                }
                self.pings.fetch_add(1, Ordering::SeqCst)
            }
            Some(&PONG) if frame.get(5..) == Some(PAUSING_NOTE) => {
                self.notes.fetch_add(1, Ordering::SeqCst)
            }
            Some(&PONG) => self.pongs.fetch_add(1, Ordering::SeqCst),
            _ => 0,
        };
        Ok(())
    }
    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        Ok(self.incoming.lock().await.recv().await.flatten())
    }
    async fn close(&self) -> Result<(), LinkError> {
        Ok(())
    }
}

struct Far {
    push: mpsc::UnboundedSender<Option<Bytes>>,
    answers: Arc<AtomicBool>,
    pings: Arc<AtomicUsize>,
    notes: Arc<AtomicUsize>,
}

fn scripted() -> (Scripted, Far) {
    let (push, incoming) = mpsc::unbounded_channel();
    let pings = Arc::new(AtomicUsize::new(0));
    let notes = Arc::new(AtomicUsize::new(0));
    let answers = Arc::new(AtomicBool::new(false));
    let link = Scripted {
        incoming: tokio::sync::Mutex::new(incoming),
        echo: push.clone(),
        answers: answers.clone(),
        pings: pings.clone(),
        pongs: Arc::new(AtomicUsize::new(0)),
        notes: notes.clone(),
    };
    (link, Far { push, answers, pings, notes })
}

const EVERY: Duration = Duration::from_millis(20);

/// A dialer's kept circuit, its `mux` hello answered, its keepalive every [`EVERY`].
async fn dialer(owner: &Arc<()>) -> (Arc<super::Mux>, Far) {
    let (link, far) = scripted();
    let (mux, said) = start_dialer(
        Box::new(link),
        Arc::new(Stats::default()),
        Arc::downgrade(owner),
        EVERY,
        Duration::from_secs(3600),
        Arc::default(),
    );
    far.push.send(Some(Bytes::from_static(br#"{"ok":true}"#))).unwrap();
    said.await.unwrap().unwrap();
    (mux, far)
}

async fn settle() {
    tokio::time::sleep(Duration::from_millis(30)).await;
}

#[tokio::test]
async fn a_circuit_whose_far_machine_pauses_gets_no_ping_and_is_not_declared_dead() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    far.push.send(Some(record(PONG, 0, PAUSING_NOTE))).unwrap();
    settle().await;
    assert!(mux.far_pausing());
    let before = far.pings.load(Ordering::SeqCst);
    // Ten keepalive periods of silence: a live far machine would be pinged, a silent one dropped.
    tokio::time::sleep(EVERY * 10).await;
    assert_eq!(far.pings.load(Ordering::SeqCst), before, "no ping to a paused machine");
    assert!(!mux.is_closed(), "a paused machine's silence is not a dead circuit");
}

#[tokio::test]
async fn a_circuit_that_ends_while_its_far_machine_pauses_is_not_reopened() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    far.push.send(Some(record(PONG, 0, PAUSING_NOTE))).unwrap();
    settle().await;
    // The relay idle-closes the circuit under the dialer.
    far.push.send(None).unwrap();
    settle().await;
    assert!(mux.is_closed());
    assert!(!mux.wants_reopen(), "a reopen would wake the paused machine");
}

#[tokio::test]
async fn the_machines_word_that_it_is_awake_ends_it() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    far.push.send(Some(record(PONG, 0, PAUSING_NOTE))).unwrap();
    settle().await;
    assert!(mux.far_pausing());
    far.push.send(Some(record(PONG, 0, super::AWAKE_NOTE))).unwrap();
    settle().await;
    assert!(!mux.far_pausing(), "the machine is back");
    // Ended now, it is reopened as before.
    far.push.send(None).unwrap();
    settle().await;
    assert!(mux.wants_reopen());
}

/// The answer to a ping sent just before the note comes after it. It used to end the quiet, and
/// the next keepalive woke the machine as it paused.
#[tokio::test(start_paused = true)]
async fn an_answer_on_its_way_into_the_pause_does_not_end_it() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    mux.hold();
    far.push.send(Some(record(PONG, 0, PAUSING_NOTE))).unwrap();
    far.push.send(Some(record(PONG, 0, &[]))).unwrap();
    settle().await;
    assert!(mux.far_pausing());
    let before = far.pings.load(Ordering::SeqCst);
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(far.pings.load(Ordering::SeqCst), before, "packets in a 10 min pause");
    // A record long after, from a daemon that sends no word of its own: it runs.
    far.push.send(Some(record(PONG, 0, &[]))).unwrap();
    settle().await;
    assert!(!mux.far_pausing());
}

#[tokio::test]
async fn without_the_note_nothing_changes() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    assert!(!mux.far_pausing());
    far.push.send(None).unwrap();
    settle().await;
    assert!(mux.wants_reopen(), "a circuit that ended under the dialer is reopened");
}

#[tokio::test]
async fn the_serving_machine_tells_each_kept_circuit_it_serves() {
    let (link, far) = scripted();
    let mux =
        super::Mux::new(Box::new(link), Role::Server, Arc::new(Stats::default()), Arc::default());
    super::serving(&mux);
    let told = super::announce_pausing().await;
    assert!(told >= 1, "told {told}");
    assert_eq!(far.notes.load(Ordering::SeqCst), 1);
    let gone: Weak<super::Mux> = Arc::downgrade(&mux);
    drop(mux);
    assert!(gone.upgrade().is_none());
}

/// A held circuit (`hub_carrier_hold.rs`) with no stream is pinged every period like a busy one,
/// so a far end that went away is closed here (and reopened) before a dial hedges on it; an
/// unheld idle one keeps the 9 min ping.
#[tokio::test]
async fn a_held_idle_circuit_is_pinged_and_closed_when_silent() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    mux.hold();
    // A live far machine answers: the held circuit is pinged every period and stays open.
    far.answers.store(true, Ordering::SeqCst);
    tokio::time::sleep(EVERY * 6).await;
    assert!(far.pings.load(Ordering::SeqCst) >= 3, "a held circuit is pinged every period");
    assert!(!mux.is_closed(), "an answered held circuit stays open");
    // The far end went away: its silence past two periods closes the circuit.
    far.answers.store(false, Ordering::SeqCst);
    tokio::time::sleep(EVERY * 6).await;
    assert!(mux.is_closed(), "unanswered pings on a held circuit close it");
    assert!(mux.wants_reopen(), "and the reopen loop opens it again");
}

#[tokio::test]
async fn an_unheld_idle_circuit_keeps_the_slow_ping() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    // A live far machine: the busy window's ping is answered (an unanswered one is a dead circuit).
    far.answers.store(true, Ordering::SeqCst);
    // Past the opening busy window (two periods), then four more.
    tokio::time::sleep(EVERY * 3).await;
    let before = far.pings.load(Ordering::SeqCst);
    tokio::time::sleep(EVERY * 4).await;
    assert_eq!(far.pings.load(Ordering::SeqCst), before, "no fast ping to an idle unheld circuit");
    assert!(!mux.is_closed());
}

#[tokio::test]
async fn a_held_circuit_whose_far_machine_pauses_gets_no_ping() {
    let owner = Arc::new(());
    let (mux, far) = dialer(&owner).await;
    mux.hold();
    far.push.send(Some(record(PONG, 0, PAUSING_NOTE))).unwrap();
    settle().await;
    let before = far.pings.load(Ordering::SeqCst);
    tokio::time::sleep(EVERY * 10).await;
    assert_eq!(far.pings.load(Ordering::SeqCst), before, "holding never wakes a paused machine");
    assert!(!mux.is_closed());
}

/// Before a VM pauses, idle outbound `Role::Dialer` kept circuits are closed so remote peers and
/// relays cannot send packets mid-freeze and wake Freestyle (cmux#77188). Non-held idle circuits
/// suppress auto-reopen; held circuits keep `wants_reopen` for after resume; active streams stay
/// open.
#[tokio::test]
async fn close_idle_dialers_closes_idle_and_spares_busy_streams() {
    let owner = Arc::new(());
    let (idle_unheld, _far1) = dialer(&owner).await;
    let (idle_held, _far2) = dialer(&owner).await;
    idle_held.hold();
    let (busy, _far3) = dialer(&owner).await;
    let _active = busy.register(1, None).expect("registered active stream");

    let circuits = vec![idle_unheld.clone(), idle_held.clone(), busy.clone()];
    let closed = super::close_idle_dialers(circuits).await;
    assert_eq!(closed, 2, "only the two idle dialer circuits should close");
    assert!(idle_unheld.is_closed());
    assert!(!idle_unheld.wants_reopen(), "unheld idle circuit should not blast reopen on resume");
    assert!(idle_held.is_closed());
    assert!(idle_held.wants_reopen(), "held circuit should reopen after pause_quiet ends");
    assert!(!busy.is_closed(), "active stream must not be cut for a pause");

    busy.close().await;
}
