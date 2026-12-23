use super::*;
use cmux_remote_protocol::REMOTE_PROTOCOL_VERSION;

fn test_peer(
    id: ConnectionId,
) -> (Peer, mpsc::Receiver<Outbound>, watch::Receiver<Option<CloseNotice>>) {
    let (sender, outbound) = mpsc::channel(8);
    let (shutdown_tx, shutdown_rx) = watch::channel(None);
    let (silent_expiry, _) = watch::channel(false);
    let peer = Peer {
        id,
        outbound: OutboundSender {
            sender,
            queued_bytes: Arc::new(AtomicUsize::new(0)),
            maximum_queue_bytes: 64 * 1024,
        },
        shutdown: shutdown_tx,
        silent_expiry,
    };
    (peer, outbound, shutdown_rx)
}

#[tokio::test(start_paused = true)]
async fn cleanup_loop_parks_when_idle_backs_off_when_passive_and_wakes_on_work_or_drop() {
    let relay = Relay::new(RelayConfig::default()).unwrap();
    let cleanup = relay.spawn_cleanup();

    // Empty relay: 10 seconds pass with zero 1 Hz cleanup ticks.
    tokio::time::sleep(Duration::from_secs(10)).await;
    assert_eq!(
        relay.inner.cleanup_ticks.load(Ordering::Relaxed),
        0,
        "empty relay must not tick cleanup every second"
    );

    // Registering a daemon control wakes cleanup immediately into its 1 Hz sweep.
    let (peer, _outbound, _shutdown) = test_peer(1);
    relay
        .register(
            peer,
            REMOTE_PROTOCOL_VERSION,
            "park-slot".to_owned(),
            "provider-ticket".to_owned(),
        )
        .await
        .unwrap();
    assert_eq!(relay.health().await.daemon_slots, 1);

    tokio::time::sleep(Duration::from_secs(3)).await;
    let active_ticks = relay.inner.cleanup_ticks.load(Ordering::Relaxed);
    assert!(active_ticks >= 2, "registration must wake cleanup loop into 1 Hz sweeps");

    // When active state clears but a passive 1-hour lapsed entry remains, cleanup must not spin
    // at 1 Hz — it sleeps until the passive deadline instead.
    {
        let mut state = relay.inner.state.lock().await;
        state.controls.clear();
        state.attachments.clear();
        state.slot_usage.clear();
        state.lapsed.insert("park-slot".to_owned(), Instant::now());
    }
    tokio::time::sleep(Duration::from_secs(2)).await;
    let passive_base = relay.inner.cleanup_ticks.load(Ordering::Relaxed);
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert_eq!(
        relay.inner.cleanup_ticks.load(Ordering::Relaxed),
        passive_base,
        "passive lapsed entry must not cause 1 Hz cleanup ticks"
    );

    // Once passive tables also clear, the loop parks indefinitely with zero ticks.
    {
        let mut state = relay.inner.state.lock().await;
        state.lapsed.clear();
    }
    relay.inner.cleanup_wake.notify_one();
    tokio::time::sleep(Duration::from_secs(2)).await;
    let idle_base = relay.inner.cleanup_ticks.load(Ordering::Relaxed);
    tokio::time::sleep(Duration::from_secs(60)).await;
    assert_eq!(
        relay.inner.cleanup_ticks.load(Ordering::Relaxed),
        idle_base,
        "empty relay must park back to zero ticks"
    );

    // Dropping the relay wakes the parked cleanup task so it exits immediately.
    drop(relay);
    tokio::time::timeout(Duration::from_secs(1), cleanup)
        .await
        .expect("dropping relay must wake and end parked cleanup task")
        .unwrap();
}
