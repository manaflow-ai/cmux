//! A kept circuit knows whether the far machine closed it (its acpmux stopped or restarted) or
//! its link failed (silence, a timeout, a relay drop), so a punched circuit closed by a far
//! restart is not counted as a punch that did not last (`punch::Punches::far_closed`).

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use cmux_remote::link::{FrameLink, LinkError};
use tokio::sync::mpsc;

use super::{Stats, start_dialer};

/// A link whose receives are what the test pushes: a frame, a clean end, or an error.
struct Scripted {
    incoming: tokio::sync::Mutex<mpsc::UnboundedReceiver<Result<Option<Bytes>, LinkError>>>,
}

#[async_trait]
impl FrameLink for Scripted {
    fn description(&self) -> &str {
        "scripted"
    }
    fn maximum_frame_bytes(&self) -> usize {
        65_535
    }
    async fn send(&self, _frame: Bytes) -> Result<(), LinkError> {
        Ok(())
    }
    async fn receive(&self) -> Result<Option<Bytes>, LinkError> {
        match self.incoming.lock().await.recv().await {
            Some(next) => next,
            None => std::future::pending().await,
        }
    }
    async fn close(&self) -> Result<(), LinkError> {
        Ok(())
    }
}

async fn dialer(
    owner: &Arc<()>,
) -> (Arc<super::Mux>, mpsc::UnboundedSender<Result<Option<Bytes>, LinkError>>) {
    let (push, incoming) = mpsc::unbounded_channel();
    let link = Scripted { incoming: tokio::sync::Mutex::new(incoming) };
    let (mux, said) = start_dialer(
        Box::new(link),
        Arc::new(Stats::default()),
        Arc::downgrade(owner),
        Duration::from_secs(3600),
        Duration::from_secs(3600),
    );
    push.send(Ok(Some(Bytes::from_static(br#"{"ok":true}"#)))).unwrap();
    said.await.unwrap().unwrap();
    (mux, push)
}

#[tokio::test]
async fn a_circuit_the_far_machine_closed_says_so() {
    let owner = Arc::new(());
    let (mux, push) = dialer(&owner).await;
    push.send(Ok(None)).unwrap();
    assert!(mux.closed_within(Duration::from_secs(2)).await);
    assert!(mux.far_closed());
}

#[tokio::test]
async fn a_circuit_whose_link_failed_was_not_closed_by_the_far_machine() {
    let owner = Arc::new(());
    let (mux, push) = dialer(&owner).await;
    push.send(Err(LinkError::Transport(
        "relay circuit became unavailable (peer-disconnected)".into(),
    )))
    .unwrap();
    assert!(mux.closed_within(Duration::from_secs(2)).await);
    assert!(!mux.far_closed());
}

#[tokio::test]
async fn a_circuit_this_machine_closed_was_not_closed_by_the_far_machine() {
    let owner = Arc::new(());
    let (mux, _push) = dialer(&owner).await;
    mux.close().await;
    assert!(mux.is_closed());
    assert!(!mux.far_closed());
}

#[tokio::test]
async fn preserve_quiet_carries_idle_age_across_reopen() {
    let owner = Arc::new(());
    let (mux, _push) = dialer(&owner).await;
    mux.preserve_quiet(Duration::from_secs(120));
    assert!(
        mux.quiet_for() >= Duration::from_secs(119),
        "reopened circuit must retain previous idle duration instead of resetting to 0"
    );
    mux.hold();
    assert_eq!(mux.quiet_for(), Duration::ZERO, "held circuits never idle out");
}

#[tokio::test]
async fn consent_required_stream_refusal_logs_info_only_once_per_circuit() {
    let owner = Arc::new(());
    let (mux, _push) = dialer(&owner).await;
    assert!(!mux.consent_refusal_logged.load(std::sync::atomic::Ordering::Relaxed));

    let other = super::ServiceRefusal::new("service.off", "off");
    mux.log_stream_refusal(&other);
    assert!(
        !mux.consent_refusal_logged.load(std::sync::atomic::Ordering::Relaxed),
        "non-consent refusal must not suppress consent_required first-log"
    );

    let consent = super::ServiceRefusal::new(
        crate::machine_record::CONSENT_REQUIRED,
        "this machine's owner has not granted control from elsewhere",
    );
    mux.log_stream_refusal(&consent);
    assert!(mux.consent_refusal_logged.load(std::sync::atomic::Ordering::Relaxed));
    mux.log_stream_refusal(&consent);
    assert!(mux.consent_refusal_logged.load(std::sync::atomic::Ordering::Relaxed));
}
