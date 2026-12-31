//! The same pause while a daemon is asking for a ticket or waiting to ask again.

use super::*;

struct NoCircuits;

#[async_trait]
impl RelayIncoming for NoCircuits {
    async fn incoming(self: Arc<Self>, _link: Box<dyn FrameLink>) {
        panic!("the stand-in relay only registers a daemon");
    }
}

const FIRST_DIAL: Duration = Duration::from_secs(90);

#[derive(Clone, Copy)]
enum Pause {
    Fetch,
    BothClocks,
    Answered,
    Backoff,
    None,
}

async fn exercise(pause: Pause, recovers: bool) {
    // Six failures put the seventh at the 60 s ceiling. This draw gives a reproducible
    // 57 s wait, long enough to miss a first dial after the 35 s callback timeout.
    liveness::TEST_JITTER.set(Some(0.95));
    let (requests, mut mint) = mpsc::unbounded_channel();
    let credentials = RelayCredentialSource::callback(move || {
        let (reply, answer) = oneshot::channel();
        requests.send(reply).unwrap();
        async move { answer.await.unwrap() }
    });
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let registration = spawn_relay_daemon_registration(
        Arc::new(NoCircuits),
        test_daemon_config(listener.local_addr().unwrap()),
        credentials,
        "test",
    )
    .unwrap();
    let mut state = registration.state();
    for _ in 0..6 {
        mint.recv().await.unwrap().send(Err(())).unwrap();
    }
    let mut pending = mint.recv().await;
    if matches!(pause, Pause::Backoff) {
        state.borrow_and_update();
        pending.take().unwrap().send(Err(())).unwrap();
        state.changed().await.unwrap();
    }
    // The pending fetch either answers on resume or reaches its original timeout.
    if !matches!(pause, Pause::None) {
        test_wall::jump(Duration::from_secs(600));
    }
    if matches!(pause, Pause::BothClocks) {
        tokio::time::advance(Duration::from_secs(600)).await;
    }
    let start = Instant::now();
    let next = if matches!(pause, Pause::Answered) {
        Ok(pending.take())
    } else {
        tokio::time::timeout(FIRST_DIAL, mint.recv()).await
    };
    if matches!(pause, Pause::None) {
        assert!(next.is_err(), "an ordinary timeout still backs off");
        let _retry = mint.recv().await.unwrap();
        assert_eq!(start.elapsed(), Duration::from_secs(92));
        registration.shutdown().await;
        return;
    }
    let next = next.expect("no new request inside the first dial").unwrap();
    let elapsed = start.elapsed();

    match pause {
        Pause::Fetch => assert_eq!(elapsed, CREDENTIAL_CALLBACK_TIMEOUT),
        _ => assert!(elapsed <= CHECK_INTERVAL),
    }
    if !recovers {
        next.send(Err(())).unwrap();
        let following = mint.recv().await.unwrap();
        assert_eq!(start.elapsed() - elapsed, Duration::from_millis(950));
        following.send(Err(())).unwrap();
        let third = mint.recv().await.unwrap();
        assert_eq!(start.elapsed() - elapsed, Duration::from_millis(2850));
        assert!(matches!(*state.borrow(), RegistrationState::CredentialUnavailable { .. }));
        registration.shutdown().await;
        assert!(third.is_closed());
    } else {
        // Run real loopback I/O on the remaining budget, without auto-advancing past it.
        tokio::time::resume();
        next.send(Ok(signed_ticket(unix_wall(), 3600))).unwrap();
        tokio::time::timeout_at(start + FIRST_DIAL, async {
            let (stream, _) = listener.accept().await.unwrap();
            let (mut socket, _) = accept_with_authorization(stream).await;
            assert!(matches!(receive_test_control(&mut socket).await,
                RelayControl::Register { slot, .. } if slot == "clock-jump-slot"));
            send_test_control(&mut socket, &RelayControl::Registered { lease_seconds: 30 }).await;
            state.wait_for(|s| *s == RegistrationState::Registered).await.unwrap();
            eprintln!("first Registered after resume: {:?}", start.elapsed());
            assert!(mint.try_recv().is_err());
        })
        .await
        .expect("the relay did not confirm registration inside the first dial");
        registration.shutdown().await;
    }
}

#[tokio::test(start_paused = true)]
async fn resume_during_ticket_fetch() {
    exercise(Pause::Fetch, true).await;
}

#[tokio::test(start_paused = true)]
async fn resume_during_ticket_fetch_with_both_clocks_running() {
    exercise(Pause::BothClocks, true).await;
}

#[tokio::test(start_paused = true)]
async fn resume_keeps_an_answer_to_the_pending_request() {
    exercise(Pause::Answered, true).await;
}

#[tokio::test(start_paused = true)]
async fn resume_during_ticket_backoff() {
    exercise(Pause::Backoff, true).await;
}

#[tokio::test(start_paused = true)]
async fn resume_during_a_continuing_outage_restarts_backoff() {
    exercise(Pause::Fetch, false).await;
}

#[tokio::test(start_paused = true)]
async fn a_stalled_ticket_without_a_pause_keeps_backoff() {
    exercise(Pause::None, true).await;
}
