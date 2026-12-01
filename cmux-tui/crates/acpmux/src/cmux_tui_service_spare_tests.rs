use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use cmux_remote::resume_hold::Parking;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

use super::*;

const BANNER: &[u8] = b"SSH-2.0-OpenSSH_test\r\n";

/// A far machine: its parking serves each transport, and a new pipe reaches a fake sshd that
/// sends its banner, then echoes until EOF and closes. `opened` counts the sshd connections.
struct Far {
    parking: Arc<Parking<DuplexStream>>,
    opened: Arc<AtomicUsize>,
    closed: Arc<AtomicUsize>,
}

impl Far {
    fn new() -> Self {
        Self {
            parking: Parking::new(Duration::from_secs(5)),
            opened: Arc::new(AtomicUsize::new(0)),
            closed: Arc::new(AtomicUsize::new(0)),
        }
    }

    /// One transport to this far machine, as a carrier stream past its service answer.
    fn dial(&self) -> DuplexStream {
        let (near, far) = tokio::io::duplex(64 * 1024);
        let (parking, opened, closed) =
            (self.parking.clone(), self.opened.clone(), self.closed.clone());
        tokio::spawn(async move {
            parking
                .serve(far, "dialer", || async move {
                    opened.fetch_add(1, Ordering::SeqCst);
                    let (ours, mut sshd) = tokio::io::duplex(64 * 1024);
                    tokio::spawn(async move {
                        sshd.write_all(BANNER).await.ok();
                        let mut buf = [0u8; 1024];
                        loop {
                            match sshd.read(&mut buf).await {
                                Ok(0) | Err(_) => break,
                                Ok(n) => {
                                    if sshd.write_all(&buf[..n]).await.is_err() {
                                        break;
                                    }
                                }
                            }
                        }
                        let _ = sshd.shutdown().await;
                        closed.fetch_add(1, Ordering::SeqCst);
                    });
                    Ok::<_, String>(ours)
                })
                .await;
        });
        near
    }
}

fn spare_on(far: &Arc<Far>) -> Spare {
    let redial_far = far.clone();
    Spare::start(
        far.dial(),
        move || {
            let far = redial_far.clone();
            async move { Ok(far.dial()) }
        },
        "iroh-relay".into(),
    )
}

async fn until(what: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !what() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("in time");
}

#[tokio::test]
async fn a_taken_spare_hands_over_the_banner_already_read_and_carries_the_pipe() {
    let far = Arc::new(Far::new());
    let spares =
        Spares::new(Duration::from_secs(60), Duration::from_secs(60), Duration::from_millis(5));
    let made = far.clone();
    spares.want(
        "m",
        22,
        move || {
            let far = made.clone();
            async move { Ok(spare_on(&far)) }
        },
        || true,
    );
    until(|| spares.ready("m", 22)).await;
    // The banner arrives at the spare before any dial asks for it.
    tokio::time::sleep(Duration::from_millis(50)).await;
    let claimed = spares.take("m", 22).await.expect("a spare");
    assert_eq!(claimed.first, BANNER, "the banner was read ahead");
    assert_eq!(claimed.via, "iroh-relay");
    let mut io = claimed.io;
    io.write_all(b"hello").await.unwrap();
    let mut back = [0u8; 5];
    io.read_exact(&mut back).await.unwrap();
    assert_eq!(&back, b"hello", "the taken spare carries the pipe both ways");
    // A new spare opens behind the one taken.
    until(|| spares.ready("m", 22)).await;
    assert_eq!(far.opened.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn an_old_spare_is_replaced_and_retired_cleanly() {
    let far = Arc::new(Far::new());
    let spares =
        Spares::new(Duration::from_millis(100), Duration::from_secs(60), Duration::from_millis(5));
    let made = far.clone();
    spares.want(
        "m",
        22,
        move || {
            let far = made.clone();
            async move { Ok(spare_on(&far)) }
        },
        || true,
    );
    until(|| far.opened.load(Ordering::SeqCst) >= 3).await;
    // Each replaced spare ends on the far side: its sshd saw EOF and closed, and the far
    // machine parks none of them as broken.
    until(|| far.closed.load(Ordering::SeqCst) >= 2).await;
    until(|| far.parking.len() <= 1).await;
}

#[tokio::test]
async fn a_spare_the_far_side_closed_is_never_handed_out() {
    let spares =
        Spares::new(Duration::from_secs(60), Duration::from_secs(60), Duration::from_secs(60));
    let (near, far) = tokio::io::duplex(1024);
    drop(far);
    let near = std::sync::Mutex::new(Some(near));
    spares.want(
        "m",
        22,
        move || {
            let first = near.lock().unwrap().take();
            async move {
                let first = first.ok_or("one")?;
                Ok(Spare::start(
                    first,
                    || async { Err::<DuplexStream, _>("gone".to_owned()) },
                    "hub".into(),
                ))
            }
        },
        || true,
    );
    until(|| spares.pairs().get(&("m".to_owned(), 22)).is_some_and(|p| p.spare.is_some())).await;
    until(|| !spares.ready("m", 22)).await;
    assert!(spares.take("m", 22).await.is_none());
}

#[tokio::test]
async fn no_spare_once_the_circuit_is_not_held_or_a_spare_was_refused() {
    let far = Arc::new(Far::new());
    let spares =
        Spares::new(Duration::from_secs(60), Duration::from_secs(60), Duration::from_millis(5));
    let made = far.clone();
    spares.want(
        "m",
        22,
        move || {
            let far = made.clone();
            async move { Ok(spare_on(&far)) }
        },
        || false,
    );
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert!(!spares.ready("m", 22));
    assert_eq!(far.opened.load(Ordering::SeqCst), 0, "not held: no spare is opened");

    let tries = Arc::new(AtomicUsize::new(0));
    let counted = tries.clone();
    spares.want(
        "n",
        22,
        move || {
            counted.fetch_add(1, Ordering::SeqCst);
            async { Err::<Spare, _>("consent_required".to_owned()) }
        },
        || true,
    );
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(tries.load(Ordering::SeqCst), 1, "a refused spare is not asked again");
}

#[test]
fn spares_are_opt_in() {
    assert!(!enabled(None));
    assert!(!enabled(Some("")));
    assert!(!enabled(Some("0")));
    assert!(enabled(Some("1")));
    assert!(enabled(Some(" on ")));
    let dial = dial_json("iroh-relay");
    assert_eq!(dial["circuit"], "kept");
    assert_eq!(dial["ms"]["stream"], 0.0);
}
