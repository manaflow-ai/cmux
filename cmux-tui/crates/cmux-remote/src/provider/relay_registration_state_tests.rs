//! A registration's reported state through a mint outage and a clock jump past its ticket
//! (split out of `relay_tests.rs`).

use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

use tokio::net::TcpListener;
use tokio::task::JoinHandle;

use super::tests::{
    accept_with_authorization, receive_test_control, refuse_standbys, send_test_control,
};
use super::*;

/// A signed Register ticket (`v2.<claims>.signature`) issued at `issued` (unix seconds) that
/// lives `seconds`: the daemon reads only its lifetime; this relay reads its expiry.
fn signed_ticket(issued: u64, seconds: u64) -> String {
    use base64::Engine as _;
    let claims = serde_json::json!({
        "version": 2,
        "issuer": "relay.test",
        "permission": "register",
        "role": "daemon",
        "slot": "clock-jump-slot",
        "circuit": null,
        "lane": null,
        "generation": null,
        "issued_at_unix": issued,
        "expires_at_unix": issued + seconds,
    });
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(serde_json::to_vec(&claims).unwrap());
    format!("v2.{payload}.signature")
}

fn ticket_expiry(ticket: &str) -> u64 {
    use base64::Engine as _;
    let claims = ticket.split('.').nth(1).unwrap();
    let claims = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(claims).unwrap();
    let claims: serde_json::Value = serde_json::from_slice(&claims).unwrap();
    claims["expires_at_unix"].as_u64().unwrap()
}

/// This thread's wall clock in unix seconds (`test_wall`'s lead included): the true time on a
/// machine that resumed, which the mint and the relay also read.
fn unix_wall() -> u64 {
    wall_now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs()
}

/// Fault F21 (design `remote-cloud-durability.md`): `clock-jump` 2 h plus `ticket-expire`. A
/// paused VM resumes with its wall clock 2 h ahead and its monotonic clock where it stopped;
/// the relay retired the registration long ago (its socket is silent, not closed) and the
/// ticket in hand expired by the relay's clock. The registration registers again exactly once,
/// with a fresh ticket the relay takes, and then stays: no storm of Registers, no expired
/// ticket sent.
#[tokio::test(flavor = "current_thread")]
async fn a_two_hour_clock_jump_past_the_tickets_expiry_registers_again_exactly_once() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    const TICKET_SECONDS: u64 = 60;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let registers = Arc::new(AtomicUsize::new(0));
    let expired_sent = Arc::new(AtomicUsize::new(0));
    let frozen = Arc::new(AtomicBool::new(false));
    // The relay: each socket Registers (refused when its ticket expired by the relay's
    // clock, the shared wall clock), then answers pings until the pause freezes it.
    let relay = tokio::spawn({
        let registers = registers.clone();
        let expired_sent = expired_sent.clone();
        let frozen = frozen.clone();
        async move {
            loop {
                let (stream, _) = listener.accept().await.unwrap();
                let (mut socket, _) = accept_with_authorization(stream).await;
                let RelayControl::Register { ticket, .. } = receive_test_control(&mut socket).await
                else {
                    panic!("the daemon's first control was not a Register");
                };
                registers.fetch_add(1, AtomicOrdering::SeqCst);
                if ticket_expiry(&ticket) <= unix_wall() {
                    expired_sent.fetch_add(1, AtomicOrdering::SeqCst);
                    let error = RelayControl::Error {
                        code: "ticket-expired".into(),
                        message: "ticket expired".into(),
                        retryable: false,
                    };
                    send_test_control(&mut socket, &error).await;
                    continue;
                }
                send_test_control(&mut socket, &RelayControl::Registered { lease_seconds: 30 })
                    .await;
                let frozen = frozen.clone();
                tokio::spawn(async move {
                    while let Some(Ok(message)) = socket.next().await {
                        if frozen.load(AtomicOrdering::SeqCst) {
                            // Retired during the pause: the socket stays open and silent.
                            std::future::pending::<()>().await;
                        }
                        if let Message::Text(text) = message
                            && let Ok(RelayControl::Ping { nonce, .. }) =
                                serde_json::from_str(&text)
                        {
                            send_test_control(&mut socket, &RelayControl::Pong { nonce }).await;
                        }
                    }
                });
            }
        }
    });
    let minted = Arc::new(AtomicUsize::new(0));
    let credentials = RelayCredentialSource::callback({
        let minted = minted.clone();
        move || {
            minted.fetch_add(1, AtomicOrdering::SeqCst);
            let ticket = signed_ticket(unix_wall(), TICKET_SECONDS);
            async move { Ok::<_, ()>(ticket) }
        }
    });
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-clock-jump", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = register_relay_daemon_with_credentials(
        daemon,
        RelayDaemonConfig {
            endpoint: Url::parse(&format!("relay+ws://{address}")).unwrap(),
            slot: "clock-jump-slot".into(),
            ticket: String::new(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(2),
        },
        credentials,
    )
    .await
    .unwrap();
    assert_eq!(registers.load(AtomicOrdering::SeqCst), 1);

    // The pause: the relay retires the registration, and the machine resumes 2 h later by the
    // wall clock, past the ticket's expiry; the monotonic clock did not move.
    frozen.store(true, AtomicOrdering::SeqCst);
    test_wall::jump(Duration::from_secs(2 * 3_600));
    tokio::time::timeout(Duration::from_secs(5), async {
        while registers.load(AtomicOrdering::SeqCst) < 2 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the registration did not register again after the jump");
    frozen.store(false, AtomicOrdering::SeqCst);
    // A storm shows within a few check intervals; none comes.
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(
        (registers.load(AtomicOrdering::SeqCst), expired_sent.load(AtomicOrdering::SeqCst)),
        (2, 0),
        "Registers after the jump (and with an expired ticket), {} tickets minted",
        minted.load(AtomicOrdering::SeqCst)
    );
    tokio::time::timeout(Duration::from_secs(2), registration.shutdown()).await.unwrap();
    relay.abort();
}

/// Fault `mint-stall`: a ticket mint that never answers holds no registration in
/// `Registering` forever. The fetch fails at [`CREDENTIAL_CALLBACK_TIMEOUT`] as a credential
/// source failure, and the registration reads `credential-unavailable`.
#[tokio::test(start_paused = true)]
async fn a_stalled_mint_is_credential_unavailable_after_its_bound() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-mint-stall", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let registration = spawn_relay_daemon_registration(
        daemon,
        RelayDaemonConfig {
            endpoint: Url::parse("relay+ws://127.0.0.1:9").unwrap(),
            slot: "mint-stall-slot".into(),
            ticket: String::new(),
            maximum_frame_bytes: 65_535,
            control_timeout: Duration::from_secs(1),
        },
        RelayCredentialSource::callback(std::future::pending::<Result<String, ()>>),
        "test",
    )
    .unwrap();
    let mut state = registration.state();
    let started = Instant::now();
    let unavailable =
        state.wait_for(|s| s.reason().is_some()).await.expect("the registration ended").clone();
    assert_eq!(started.elapsed(), CREDENTIAL_CALLBACK_TIMEOUT);
    assert!(
        matches!(&unavailable, RegistrationState::CredentialUnavailable { error }
            if error.contains("callback timed out")),
        "{unavailable:?}"
    );
    registration.shutdown().await;
}

/// A relay that takes a registration, refuses its Standbys and reports each Register, and each
/// registration's end: whether the daemon asked for it with a Close.
fn closing_relay(listener: TcpListener) -> (mpsc::UnboundedReceiver<Option<bool>>, JoinHandle<()>) {
    let (seen, events) = mpsc::unbounded_channel();
    let relay = tokio::spawn(async move {
        loop {
            let (mut socket, _, control) = tests::accept_skipping_standbys(&listener).await;
            assert!(matches!(control, RelayControl::Register { .. }), "{control:?}");
            send_test_control(&mut socket, &RelayControl::Registered { lease_seconds: 30 }).await;
            let _ = seen.send(None);
            let seen = seen.clone();
            tokio::spawn(async move {
                let mut asked = false;
                while let Some(Ok(message)) = socket.next().await {
                    asked |= matches!(message, Message::Close(_));
                    if let Message::Text(text) = message
                        && let Ok(RelayControl::Ping { nonce, .. }) = serde_json::from_str(&text)
                    {
                        send_test_control(&mut socket, &RelayControl::Pong { nonce }).await;
                    }
                }
                let _ = seen.send(Some(asked));
            });
        }
    });
    (events, relay)
}

/// Just before a VM pauses the registration closes its own connection too, and the pause is told
/// once the relay has closed it. It stays away while the VM pauses, and registers again as soon as
/// the VM runs again.
#[tokio::test(flavor = "current_thread")]
async fn a_registration_told_its_vm_pauses_closes_and_returns_when_the_vm_runs_again() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (mut events, relay) = closing_relay(listener);
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-pausing", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let config =
        RelayDaemonConfig { slot: "closes-itself-slot".into(), ..test_daemon_config(address) };
    let credentials = RelayCredentialSource::callback(|| async {
        Ok::<_, ()>(signed_ticket(unix_wall(), 3_600))
    });
    let registration =
        register_relay_daemon_with_credentials(daemon, config, credentials).await.unwrap();
    assert_eq!(events.recv().await, Some(None));

    let own = |slot: &str| slot == "closes-itself-slot";
    assert_eq!(announce_closing_where(Duration::from_secs(2), own).await, 1);
    let ended = tokio::time::timeout(Duration::from_millis(200), events.recv()).await;
    assert_eq!(ended, Ok(Some(Some(true))), "the registration's connection was left open");
    let early = tokio::time::timeout(Duration::from_secs(3), events.recv()).await;
    assert!(early.is_err(), "it connected again before the VM paused: {early:?}");

    test_wall::jump(Duration::from_secs(600));
    let again = tokio::time::timeout(Duration::from_secs(3), events.recv()).await;
    assert_eq!(again, Ok(Some(None)), "it did not register again after the pause");
    registration.shutdown().await;
    relay.abort();
}

/// A start that arrives before the pause's power call cancels it and the platform takes its mark
/// away: the registration is back at once, not after [`pause_close::PARKED_HOLD`].
#[tokio::test(flavor = "current_thread")]
async fn a_registration_whose_pause_is_cancelled_returns_at_once() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (mut events, relay) = closing_relay(listener);
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-lifted", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let config = RelayDaemonConfig { slot: "lifted-slot".into(), ..test_daemon_config(address) };
    let credentials = RelayCredentialSource::callback(|| async {
        Ok::<_, ()>(signed_ticket(unix_wall(), 3_600))
    });
    let registration =
        register_relay_daemon_with_credentials(daemon, config, credentials).await.unwrap();
    assert_eq!(events.recv().await, Some(None));
    let own = |slot: &str| slot == "lifted-slot";
    assert_eq!(announce_closing_where(Duration::from_secs(2), own).await, 1);
    assert_eq!(events.recv().await, Some(Some(true)));

    announce_lifted_where(own);
    let again = tokio::time::timeout(Duration::from_secs(1), events.recv()).await;
    assert_eq!(again, Ok(Some(None)), "it did not register again when its pause was cancelled");
    registration.shutdown().await;
    relay.abort();
}

/// Someone whose Connect the relay handed over while the registration closes is served: the daemon
/// joins their circuit.
#[tokio::test(flavor = "current_thread")]
async fn a_connect_handed_over_while_the_registration_closes_is_joined() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (closing_tx, closing) = oneshot::channel::<()>();
    let (settled_tx, settled) = oneshot::channel::<()>();
    let relay = tokio::spawn(async move {
        let (mut socket, _, _) = tests::accept_skipping_standbys(&listener).await;
        send_test_control(&mut socket, &RelayControl::Registered { lease_seconds: 30 }).await;
        refuse_standbys(&listener).await;
        settled_tx.send(()).unwrap();
        // Not reading: the daemon's Close is on its way when the relay hands the Connect over.
        closing.await.unwrap();
        let incoming = RelayControl::Incoming {
            circuit: CircuitId("late".into()),
            lane: LaneToken("late-lane".into()),
            generation: 0,
            join_ticket: "join-ticket".into(),
        };
        send_test_control(&mut socket, &incoming).await;
        while let Some(Ok(_)) = socket.next().await {}
        drop(socket);
        let (stream, _) = listener.accept().await.unwrap();
        let (mut joined, _) = accept_with_authorization(stream).await;
        receive_test_control(&mut joined).await
    });
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-late", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let config = RelayDaemonConfig { slot: "late-slot".into(), ..test_daemon_config(address) };
    let credentials = RelayCredentialSource::callback(|| async {
        Ok::<_, ()>(signed_ticket(unix_wall(), 3_600))
    });
    let registration =
        register_relay_daemon_with_credentials(daemon, config, credentials).await.unwrap();
    settled.await.unwrap();
    let own = |slot: &str| slot == "late-slot";
    let announced = announce_closing_where(Duration::from_secs(10), own);
    let (told, ()) = tokio::join!(announced, async {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let _ = closing_tx.send(());
    });
    assert_eq!(told, 1);
    let first = tokio::time::timeout(Duration::from_secs(10), relay).await;
    let first = first.expect("the daemon never joined the circuit").unwrap();
    assert!(
        matches!(&first, RelayControl::Join { circuit, .. } if circuit.0 == "late"),
        "{first:?}"
    );
    registration.shutdown().await;
}

/// Runs [`pause_close::parked`] with nothing left to close; how it ended.
async fn park() -> pause_close::Parked {
    let (_told, mut pausing) = mpsc::unbounded_channel();
    let (_stop, mut shutdown) = watch::channel(false);
    let mut circuits = IncomingCircuitTasks::new(1);
    let mut wake = relay_wake::ResumeWake::start();
    pause_close::parked(&mut wake, &mut pausing, &mut circuits, &mut shutdown).await
}

/// A mark no pause follows and nobody takes away (the provider refused the pause): the
/// registration is back after [`pause_close::PARKED_HOLD`].
#[tokio::test(start_paused = true)]
async fn a_registration_no_pause_follows_returns_after_its_hold() {
    let began = Instant::now();
    assert_eq!(park().await, pause_close::Parked::Again);
    let took = began.elapsed();
    assert!(took >= pause_close::PARKED_HOLD, "{took:?}");
    assert!(took <= pause_close::PARKED_HOLD + Duration::from_millis(500), "{took:?}");
}

/// Someone who connects right after the pause wakes the VM after a second or two: that short a
/// freeze already brings the registration back at once, and a long one also ends the old circuits.
#[tokio::test(flavor = "current_thread")]
async fn a_short_freeze_brings_the_registration_back_at_once() {
    for (frozen, ended) in [
        (Duration::from_millis(1_500), pause_close::Parked::Again),
        (Duration::from_secs(600), pause_close::Parked::Outlived),
    ] {
        let began = Instant::now();
        let (got, ()) = tokio::join!(park(), async {
            tokio::time::sleep(Duration::from_millis(600)).await;
            test_wall::jump(frozen);
        });
        assert_eq!(got, ended);
        assert!(began.elapsed() < Duration::from_millis(1_500), "{:?}", began.elapsed());
    }
}

/// Just before a VM pauses, the registration also closes its open Standby sockets so the relay
/// cannot idle-close them mid-freeze and wake the VM (cmux#77188). The pause is told only once the
/// relay has closed them too: its answer to a socket just dropped would reach the frozen VM.
#[tokio::test(flavor = "current_thread")]
async fn a_registration_told_its_vm_pauses_closes_its_standbys() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (ready_tx, ready_rx) = oneshot::channel::<()>();
    let (closed_tx, mut closed_rx) = mpsc::unbounded_channel::<bool>();
    let (extra_tx, mut extra_rx) = mpsc::unbounded_channel::<()>();
    let relay = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Register { .. } = receive_test_control(&mut control).await else {
            panic!("the daemon's first control was not a Register");
        };
        send_test_control(&mut control, &RelayControl::Registered { lease_seconds: 30 }).await;
        let control_task = tokio::spawn(async move {
            while let Some(Ok(message)) = control.next().await {
                if let Message::Text(text) = message
                    && let Ok(RelayControl::Ping { nonce, .. }) = serde_json::from_str(&text)
                {
                    send_test_control(&mut control, &RelayControl::Pong { nonce }).await;
                }
            }
        });
        let mut standby_tasks = Vec::new();
        for _ in 0..standby::STANDBY_SOCKETS {
            let (stream, _) = listener.accept().await.unwrap();
            let (mut ws, _) = accept_with_authorization(stream).await;
            let RelayControl::Standby { .. } = receive_test_control(&mut ws).await else {
                panic!("expected Standby after Register");
            };
            send_test_control(&mut ws, &RelayControl::Registered { lease_seconds: 30 }).await;
            let closed_tx = closed_tx.clone();
            standby_tasks.push(tokio::spawn(async move {
                let mut asked = false;
                while let Some(Ok(msg)) = ws.next().await {
                    if matches!(msg, Message::Close(_)) {
                        asked = true;
                        // A relay some way off: its own Close takes this long to arrive.
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
                let _ = closed_tx.send(asked);
            }));
        }
        let _ = ready_tx.send(());
        // Any further connection during the pause hold would mean a Standby reopened.
        if listener.accept().await.is_ok() {
            let _ = extra_tx.send(());
        }
        control_task.abort();
        for task in standby_tasks {
            task.abort();
        }
    });
    let directory = tempfile::tempdir().unwrap();
    let auth =
        AuthDatabase::load_or_create(directory.path(), "relay-standby-pausing", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let config =
        RelayDaemonConfig { slot: "closes-standbys-slot".into(), ..test_daemon_config(address) };
    let credentials = RelayCredentialSource::callback(|| async {
        Ok::<_, ()>(signed_ticket(unix_wall(), 3_600))
    });
    let registration =
        register_relay_daemon_with_credentials(daemon, config, credentials).await.unwrap();

    tokio::time::timeout(Duration::from_secs(5), ready_rx)
        .await
        .expect("all Standby sockets registered")
        .unwrap();

    let own = |slot: &str| slot == "closes-standbys-slot";
    assert_eq!(announce_closing_where(Duration::from_secs(2), own).await, 1);
    for _ in 0..standby::STANDBY_SOCKETS {
        let closed = closed_rx.try_recv();
        assert_eq!(closed, Ok(true), "the pause was told before the relay closed every Standby");
    }
    let reopened = tokio::time::timeout(Duration::from_millis(400), extra_rx.recv()).await;
    assert!(reopened.is_err(), "Standby socket reopened during pause hold");

    registration.shutdown().await;
    relay.abort();
}

/// A relay that never answers the Close holds the pause up for [`pause_close::PAUSE_CLOSE_WAIT`]
/// in all.
#[tokio::test(flavor = "current_thread")]
async fn standbys_a_silent_relay_never_closes_end_after_the_bound() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (ready_tx, mut ready_rx) = oneshot::channel();
    tokio::spawn(async move {
        let mut open = Vec::new();
        for _ in 0..standby::STANDBY_SOCKETS {
            let (stream, _) = listener.accept().await.unwrap();
            let (mut ws, _) = accept_with_authorization(stream).await;
            let RelayControl::Standby { .. } = receive_test_control(&mut ws).await else {
                panic!("expected Standby");
            };
            send_test_control(&mut ws, &RelayControl::Registered { lease_seconds: 30 }).await;
            open.push(ws);
        }
        // Held open, never read again.
        let _ = ready_tx.send(open);
    });
    let config = tests::standby_config(address);
    let tls = RelayTls::default();
    let ticket = standby::StandbyTicket {
        credential: RelayCredential::parse("registration-ticket".to_owned()).unwrap(),
        expires: None,
    };
    let mut standbys = standby::Standbys::new(&config, RelayCircuitFraming::Single, &tls, &ticket);
    let _open = tokio::select! {
        open = &mut ready_rx => open.unwrap(),
        _ = standbys.next() => panic!("a Standby ended before the pause"),
    };

    tokio::time::pause();
    let told = Instant::now();
    assert!(standbys.close().await.is_empty());
    let took = told.elapsed();
    let bound = pause_close::PAUSE_CLOSE_WAIT;
    assert!(took >= bound && took < bound + Duration::from_millis(50), "took {took:?}");
    assert!(standbys.is_empty());
}

/// The daemon config these tests register with.
fn test_daemon_config(address: std::net::SocketAddr) -> RelayDaemonConfig {
    RelayDaemonConfig {
        endpoint: Url::parse(&format!("relay+ws://{address}")).unwrap(),
        slot: "clock-jump-slot".into(),
        ticket: String::new(),
        ..tests::standby_config(address)
    }
}

/// Just before a VM pauses (`_acpmux/watchdog_hold`), the registration sends one Ping that says
/// so, waits for its Pong, then sends nothing: a Ping or Pong after the freeze resumes the VM.
/// Before, it kept probing every second (young) or 10 s (the 30 s lease's heartbeat).
#[tokio::test(flavor = "current_thread")]
async fn a_registration_told_its_vm_pauses_pings_once_then_goes_quiet() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (pings, mut heard) = mpsc::unbounded_channel::<bool>();
    let relay = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut socket, _) = accept_with_authorization(stream).await;
        let RelayControl::Register { .. } = receive_test_control(&mut socket).await else {
            panic!("the daemon's first control was not a Register");
        };
        send_test_control(&mut socket, &RelayControl::Registered { lease_seconds: 30 }).await;
        while let Some(Ok(message)) = socket.next().await {
            if let Message::Text(text) = message
                && let Ok(RelayControl::Ping { nonce, pausing }) = serde_json::from_str(&text)
            {
                let _ = pings.send(pausing);
                send_test_control(&mut socket, &RelayControl::Pong { nonce }).await;
            }
        }
    });
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-pausing", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let config =
        RelayDaemonConfig { slot: "pings-once-slot".into(), ..test_daemon_config(address) };
    let credentials = RelayCredentialSource::callback(|| async {
        Ok::<_, ()>(signed_ticket(unix_wall(), 3_600))
    });
    let _registration =
        register_relay_daemon_with_credentials(daemon, config, credentials).await.unwrap();

    let own = |slot: &str| slot == "pings-once-slot";
    assert_eq!(registration_loop::announce_pausing_where(Duration::from_secs(2), own).await, 1);
    // Young heartbeats may come before it; the pausing Ping is answered, then nothing.
    loop {
        let pausing = tokio::time::timeout(Duration::from_secs(1), heard.recv())
            .await
            .expect("the pausing Ping was heard")
            .unwrap();
        if pausing {
            break;
        }
    }
    let after = tokio::time::timeout(Duration::from_secs(4), heard.recv()).await;
    assert!(after.is_err(), "the registration pinged after it was told its VM pauses: {after:?}");
    relay.abort();
}

/// Just before a VM pauses, the registration also drops its open Standby sockets so the relay
/// cannot idle-close them mid-freeze and wake the VM (cmux#77188).
#[tokio::test(flavor = "current_thread")]
async fn a_registration_told_its_vm_pauses_keeps_its_registration_and_drops_its_standbys() {
    use crate::identity::AuthDatabase;
    use crate::session::SessionLimits;

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let (ready_tx, ready_rx) = oneshot::channel::<()>();
    let (closed_tx, mut closed_rx) = mpsc::unbounded_channel::<()>();
    let (extra_tx, mut extra_rx) = mpsc::unbounded_channel::<()>();
    let relay = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let (mut control, _) = accept_with_authorization(stream).await;
        let RelayControl::Register { .. } = receive_test_control(&mut control).await else {
            panic!("the daemon's first control was not a Register");
        };
        send_test_control(&mut control, &RelayControl::Registered { lease_seconds: 30 }).await;
        let control_task = tokio::spawn(async move {
            while let Some(Ok(message)) = control.next().await {
                if let Message::Text(text) = message
                    && let Ok(RelayControl::Ping { nonce, .. }) = serde_json::from_str(&text)
                {
                    send_test_control(&mut control, &RelayControl::Pong { nonce }).await;
                }
            }
        });
        let mut standby_tasks = Vec::new();
        for _ in 0..standby::STANDBY_SOCKETS {
            let (stream, _) = listener.accept().await.unwrap();
            let (mut ws, _) = accept_with_authorization(stream).await;
            let RelayControl::Standby { .. } = receive_test_control(&mut ws).await else {
                panic!("expected Standby after Register");
            };
            send_test_control(&mut ws, &RelayControl::Registered { lease_seconds: 30 }).await;
            let closed_tx = closed_tx.clone();
            standby_tasks.push(tokio::spawn(async move {
                while let Some(Ok(msg)) = ws.next().await {
                    if matches!(msg, Message::Close(_)) {
                        break;
                    }
                }
                let _ = closed_tx.send(());
            }));
        }
        let _ = ready_tx.send(());
        // Any further connection during the pause hold would mean a Standby reopened.
        if listener.accept().await.is_ok() {
            let _ = extra_tx.send(());
        }
        control_task.abort();
        for task in standby_tasks {
            task.abort();
        }
    });
    let directory = tempfile::tempdir().unwrap();
    let auth = AuthDatabase::load_or_create(directory.path(), "relay-standby-quiet", true).unwrap();
    let (daemon, _clients) = RemoteDaemon::new(auth, SessionLimits::default());
    let config =
        RelayDaemonConfig { slot: "drops-standbys-slot".into(), ..test_daemon_config(address) };
    let credentials = RelayCredentialSource::callback(|| async {
        Ok::<_, ()>(signed_ticket(unix_wall(), 3_600))
    });
    let registration =
        register_relay_daemon_with_credentials(daemon, config, credentials).await.unwrap();

    tokio::time::timeout(Duration::from_secs(5), ready_rx)
        .await
        .expect("all Standby sockets registered")
        .unwrap();

    let own = |slot: &str| slot == "drops-standbys-slot";
    assert_eq!(registration_loop::announce_pausing_where(Duration::from_secs(2), own).await, 1);
    for _ in 0..standby::STANDBY_SOCKETS {
        tokio::time::timeout(Duration::from_secs(2), closed_rx.recv())
            .await
            .expect("Standby socket closed on pause")
            .unwrap();
    }
    let reopened = tokio::time::timeout(Duration::from_millis(400), extra_rx.recv()).await;
    assert!(reopened.is_err(), "Standby socket reopened during pause hold");

    registration.shutdown().await;
    relay.abort();
}
