//! The Mac's wait for a lane's stream after a dial: handed to the link that expects it, or
//! missed, and why.

use std::future::Future;
use std::time::Duration;

use tokio::sync::oneshot;

/// Why a lane's stream was not handed over.
#[derive(Debug, PartialEq, Eq)]
pub(super) enum Missed {
    /// The peer did not open it within the wait: the link goes on without the lane.
    NotOpened,
    /// The link or its tunnel went away first. Nothing waits for the lane any more, so this
    /// is no finding: a phone that closes a link at once (it dialed a spare one) left a
    /// "lane was not opened in time" line for each lane it had not opened yet.
    LinkGone,
}

/// Hands the stream `accept` yields to the link on the other end of `tx`, as `wrap` makes it.
/// Ends when the link stops waiting, when the listener ends, or after `wait`.
pub(super) async fn hand_over<S, T>(
    accept: impl Future<Output = Option<S>>,
    wait: Duration,
    mut tx: oneshot::Sender<T>,
    wrap: impl FnOnce(S) -> T,
) -> Result<(), Missed> {
    let stream = tokio::select! {
        biased;
        () = tx.closed() => return Err(Missed::LinkGone),
        accepted = tokio::time::timeout(wait, accept) => match accepted {
            Ok(Some(stream)) => stream,
            Ok(None) => return Err(Missed::LinkGone),
            Err(_) => return Err(Missed::NotOpened),
        },
    };
    tx.send(wrap(stream)).map_err(|_| Missed::LinkGone)
}

#[cfg(test)]
mod tests {
    use super::*;

    const LONG: Duration = Duration::from_secs(30);

    #[tokio::test]
    async fn a_lane_that_opens_is_handed_to_the_link() {
        let (tx, rx) = oneshot::channel();
        let handed = hand_over(async { Some(7u8) }, LONG, tx, |stream| u32::from(stream) + 1).await;
        assert_eq!(handed, Ok(()));
        assert_eq!(rx.await, Ok(8));
    }

    #[tokio::test]
    async fn a_link_closed_before_its_lanes_opened_is_not_a_lane_that_failed() {
        // The link stopped waiting (it closed 4 ms after it came up) while the lane's
        // listener still waits.
        let (tx, rx) = oneshot::channel::<u8>();
        drop(rx);
        let missed = hand_over(std::future::pending::<Option<u8>>(), LONG, tx, |stream| stream).await;
        assert_eq!(missed, Err(Missed::LinkGone));
        // The tunnel went down first: its listener ends while the link still waits.
        let (tx, _rx) = oneshot::channel::<u8>();
        let missed = hand_over(async { None::<u8> }, LONG, tx, |stream| stream).await;
        assert_eq!(missed, Err(Missed::LinkGone));
    }

    #[tokio::test]
    async fn a_lane_the_peer_never_opens_is_missed_after_the_wait() {
        let (tx, _rx) = oneshot::channel::<u8>();
        let wait = Duration::from_millis(20);
        let missed = hand_over(std::future::pending::<Option<u8>>(), wait, tx, |stream| stream).await;
        assert_eq!(missed, Err(Missed::NotOpened));
    }
}
