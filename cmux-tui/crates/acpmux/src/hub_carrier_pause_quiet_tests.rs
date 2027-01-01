//! `HubCarrier` closes both its primary and placed relay registrations (control + standby sockets)
//! when `_acpmux/watchdog_hold` calls `pause_quiet::enter()`, and re-registers cleanly on resume.
//! Keeping placed-hub registrations open across a pause caused `cmux-relay` to send `lease-expired`
//! ~16 s into every pause, waking paused cloud VMs continuously.

use super::*;

struct DualRelayTickets {
    primary: String,
    placed: String,
}

#[async_trait]
impl Tickets for DualRelayTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        serde_json::from_value(serde_json::json!({
            "relay": self.primary,
            "slot": "slot-pause-test",
            "ticket": "slot-pause-test-primary",
            "peers": [],
            "placed": [
                {
                    "relay": self.placed,
                    "ticket": "slot-pause-test-placed",
                    "expires_at": 0
                }
            ]
        }))
        .map_err(|e| e.to_string())
    }

    async fn connect(&self, _peer: &str) -> Result<CarrierAnswer, String> {
        Err("no connect in pause test".into())
    }
}

async fn start_open_relay() -> (cmux_relay::Relay, String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (listener, router) = relay.server_parts(listener);
    let handle = tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    });
    (relay, format!("relay+ws://{addr}"), handle)
}

async fn wait_slots(relay: &cmux_relay::Relay, want: usize) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        if relay.health().await.daemon_slots == want {
            return;
        }
        assert!(
            tokio::time::Instant::now() < deadline,
            "relay daemon_slots stayed at {} (wanted {want})",
            relay.health().await.daemon_slots
        );
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

/// In a process of its own: the quiet it enters is the whole process's (`pause_quiet::tests::isolated`).
#[test]
fn pause_quiet_closes_primary_and_placed_relay_registrations_and_resumes() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "pause_quiet_closes_primary_and_placed_relay_registrations_and_resumes",
        closes_and_resumes,
    );
}

async fn closes_and_resumes() {
    crate::pause_quiet::end_for_test();
    let (primary_relay, primary_url, primary_task) = start_open_relay().await;
    let (placed_relay, placed_url, placed_task) = start_open_relay().await;

    let tickets = Arc::new(DualRelayTickets { primary: primary_url, placed: placed_url });
    let carrier = HubCarrier::new(tickets, [9u8; 32], Timings::default());
    let websocket: SocketAddr = "127.0.0.1:1".parse().unwrap();
    let _serve = carrier.serve(websocket);

    wait_slots(&primary_relay, 1).await;
    wait_slots(&placed_relay, 1).await;

    // Entering pause_quiet must close BOTH the primary and placed relay registrations cleanly
    // before the VM pauses.
    crate::pause_quiet::enter();
    wait_slots(&primary_relay, 0).await;
    wait_slots(&placed_relay, 0).await;

    // Resuming re-registers cleanly on both relays.
    crate::pause_quiet::end_for_test();
    wait_slots(&primary_relay, 1).await;
    wait_slots(&placed_relay, 1).await;

    drop(_serve);
    primary_task.abort();
    placed_task.abort();
}

/// The platform took the pause back: the mark goes, as `PauseWatchdogHold.ts` takes it, and both
/// relays have this machine again at once, not after the quiet's 5 min bound.
#[cfg(target_os = "linux")]
#[test]
fn a_pause_taken_back_registers_on_both_relays_again() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_pause_taken_back_registers_on_both_relays_again",
        taken_back_registers_again,
    );
}

#[cfg(target_os = "linux")]
async fn taken_back_registers_again() {
    let (primary_relay, primary_url, primary_task) = start_open_relay().await;
    let (placed_relay, placed_url, placed_task) = start_open_relay().await;
    let dir = tempfile::tempdir().unwrap();
    let mark = dir.path().join("cmux-pausing");
    let watching = tokio::spawn(crate::daemon_pause::mark_watch::watch(
        mark.clone(),
        Duration::from_secs(3600),
        crate::daemon_pause::on_mark,
    ));
    let tickets = Arc::new(DualRelayTickets { primary: primary_url, placed: placed_url });
    let carrier = HubCarrier::new(tickets, [9u8; 32], Timings::default());
    let serve = carrier.serve("127.0.0.1:1".parse().unwrap());
    wait_slots(&primary_relay, 1).await;
    wait_slots(&placed_relay, 1).await;

    std::fs::write(&mark, b"1").unwrap();
    wait_slots(&primary_relay, 0).await;
    wait_slots(&placed_relay, 0).await;

    std::fs::remove_file(&mark).unwrap();
    let gone = std::time::Instant::now();
    wait_slots(&primary_relay, 1).await;
    wait_slots(&placed_relay, 1).await;
    println!("registered on both relays {:?} after the mark went", gone.elapsed());

    drop(serve);
    watching.abort();
    primary_task.abort();
    placed_task.abort();
}
