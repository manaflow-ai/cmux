use super::*;

#[tokio::test]
async fn a_pipe_takes_exactly_its_declared_early_bytes() {
    let mut reader: &[u8] = b"hello-world";
    let early = read_early(&mut reader, &json!({"early": 5})).await.unwrap();
    assert_eq!(early, b"hello");
    assert_eq!(reader, b"-world", "the rest is carried after the reply");
    let mut reader: &[u8] = b"untouched";
    assert!(read_early(&mut reader, &json!({})).await.unwrap().is_empty());
    assert_eq!(reader, b"untouched");
    let mut short: &[u8] = b"abc";
    let refused = read_early(&mut short, &json!({"early": 9})).await.unwrap_err();
    assert_eq!(refused.data.as_ref().and_then(|d| d.get("reason")), Some(&json!("pipe.early")));
}

#[test]
fn a_plain_pipe_to_a_port_is_held_here() {
    let held = CircuitService::CmuxTuiResume { port: 22 };
    let plain = CircuitService::CmuxTui { port: 22 };
    assert_eq!(pipe_service(&json!({"machine": "m", "port": 22}), 22, b""), (held, true));
    // The client holds it itself, or asked for a plain one.
    assert_eq!(pipe_service(&json!({"resume": true}), 22, b""), (held, false));
    assert_eq!(pipe_service(&json!({"resume": false}), 22, b""), (plain, false));
    // Early bytes would have to go out before the hold's handshake.
    assert_eq!(pipe_service(&json!({"early": 3}), 22, b"abc"), (plain, false));
    let broker = json!({"service": crate::hub_carrier::LANE_GH_BROKER_SERVICE});
    assert_eq!(
        pipe_service(&broker, 0, b""),
        (CircuitService::LaneGhBrokerResume { bulk: false }, true)
    );
    let plain_broker =
        json!({"service": crate::hub_carrier::LANE_GH_BROKER_SERVICE, "resume": false});
    assert_eq!(pipe_service(&plain_broker, 0, b"x"), (CircuitService::LaneGhBroker, false));
}

/// `_acpmux/remote.circuit`, the pipe host's redial of a pipe it holds: the held service, and no
/// hold here (a second hold would answer the host's own resume handshake).
#[test]
fn a_circuit_is_the_held_service_unheld() {
    let pipe = json!({"circuit": true, "daemonId": "far", "port": 22});
    assert_eq!(pipe_service(&pipe, 22, b""), (CircuitService::CmuxTuiResume { port: 22 }, false));
    let broker = json!({"circuit": true, "service": crate::hub_carrier::LANE_GH_BROKER_SERVICE, "bulk": true});
    assert_eq!(
        pipe_service(&broker, 0, b""),
        (CircuitService::LaneGhBrokerResume { bulk: true }, false)
    );
}

#[test]
fn only_a_far_machine_without_held_pipes_gets_a_plain_one() {
    assert!(opens_plain_instead("no such service (service.unknown)"));
    assert!(opens_plain_instead("not admitted (service.unknown_machine)"));
    assert!(!opens_plain_instead("control is not granted (consent_required)"));
    assert!(!opens_plain_instead("relay unreachable"));
}

/// The far daemon swapping builds mid-transfer (as `acpmux-update.timer` swaps it): each
/// swap ends the circuit, the far pipe host keeps sshd's connection, and this daemon's hold
/// redials and resumes. Counts the circuits the pipe rode and every byte, both ways. Each swap
/// lands once sshd has read its share, and the client's last byte waits for the last swap, so
/// every swap cuts a live pipe.
#[cfg(unix)]
#[tokio::test]
async fn a_plain_pipe_lives_through_its_far_daemon_swapping() {
    use crate::hub_carrier_pipe_host as host;
    use cmux_remote::resume_hold::Parking;
    use std::sync::Mutex as StdMutex;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::task::JoinHandle;

    const BOUND: Duration = Duration::from_secs(60);
    const SWAPS: usize = 5;
    fn pattern(seed: u64, len: usize) -> Vec<u8> {
        let mut x = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
        (0..len)
            .map(|_| {
                x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                (x >> 33) as u8
            })
            .collect()
    }
    async fn read_all<R: AsyncRead + Unpin>(mut read: R, count: &AtomicUsize) -> Vec<u8> {
        let mut got = Vec::new();
        let mut piece = vec![0u8; 16 * 1024];
        loop {
            match read.read(&mut piece).await.unwrap() {
                0 => return got,
                n => got.extend_from_slice(&piece[..n]),
            }
            count.store(got.len(), Ordering::SeqCst);
        }
    }

    let to_far = pattern(21, 6 << 20);
    let to_near = pattern(22, 2 << 20);
    let at_sshd = Arc::new(AtomicUsize::new(0));
    let at_client = AtomicUsize::new(0);
    // The far machine's sshd: one connection for the whole exchange.
    let sshd = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let target = sshd.local_addr().unwrap();
    let far = {
        let (to_near, at_sshd) = (to_near.clone(), at_sshd.clone());
        tokio::spawn(async move {
            let (conn, _) = sshd.accept().await.unwrap();
            let (read, mut write) = conn.into_split();
            let writing = async {
                write.write_all(&to_near).await.unwrap();
                write.shutdown().await.unwrap();
            };
            let (_, got) = tokio::join!(writing, read_all(read, &at_sshd));
            let again = tokio::time::timeout(Duration::from_millis(200), sshd.accept()).await;
            assert!(again.is_err(), "a swap dialed sshd again: its connection broke");
            got
        })
    };
    // The far machine's pipe host, which outlives its daemon.
    let dir = tempfile::tempdir().unwrap();
    let socket = host::socket_path(dir.path());
    let listener = host::bind(&socket).unwrap().expect("a fresh socket");
    let serving = tokio::spawn(host::serve(listener, Parking::new(RESUME_GRACE), host::IDLE_EXIT));
    // Each circuit: one far daemon's stream, bridged to the pipe host. A swap ends the newest.
    let circuits: Arc<StdMutex<Vec<JoinHandle<()>>>> = Arc::default();
    let header = host::header("near-daemon", target);
    let dial = || {
        let (socket, header, circuits) = (socket.clone(), header.clone(), circuits.clone());
        async move {
            let (near, far) = tokio::io::duplex(32 * 1024);
            let conn = host::connect(&socket, &header).await?;
            circuits.lock().unwrap().push(tokio::spawn(host::bridge(far, conn)));
            Ok::<_, String>(near)
        }
    };

    // The ssh client on this machine's `remote.pipe` socket.
    let (client, local) = tokio::io::duplex(8 * 1024);
    let (swapped, all_swapped) = tokio::sync::oneshot::channel::<()>();
    let client = async {
        let (read, mut write) = tokio::io::split(client);
        let writing = async {
            let (body, last) = to_far.split_at(to_far.len() - 1);
            write.write_all(body).await.unwrap();
            all_swapped.await.unwrap();
            write.write_all(last).await.unwrap();
            write.shutdown().await.unwrap();
        };
        tokio::join!(writing, read_all(read, &at_client)).1
    };
    let swaps = async {
        let share = to_far.len() / (SWAPS + 1);
        for swap in 0..SWAPS {
            // Each swap lands on the circuit the last one's resume opened, mid-transfer.
            while circuits.lock().unwrap().len() <= swap
                || at_sshd.load(Ordering::SeqCst) < (swap + 1) * share
            {
                tokio::time::sleep(Duration::from_millis(1)).await;
            }
            if let Some(circuit) = circuits.lock().unwrap().last() {
                circuit.abort();
            }
        }
        let _ = swapped.send(());
    };
    let first = dial().await.unwrap();
    let held = carry_held(local, first, dial, RESUME_GRACE);
    let carried = async { tokio::join!(held, client, swaps) };
    let (held, near_got, ()) =
        tokio::time::timeout(BOUND, carried).await.expect("the held pipe did not end");
    assert_eq!(held, Held::Finished);
    let far_got = far.await.unwrap();
    let rode = circuits.lock().unwrap().len();
    eprintln!(
        "{rode} circuits for {SWAPS} swaps: {} of {} bytes reached sshd, {} of {} came back",
        far_got.len(),
        to_far.len(),
        near_got.len(),
        to_near.len()
    );
    assert_eq!(far_got, to_far, "sshd lost or doubled bytes");
    assert_eq!(near_got, to_near, "the client lost or doubled bytes");
    assert!(rode > SWAPS, "the pipe rode {rode} circuits for {SWAPS} swaps");
    serving.abort();
}

/// A broker call in flight lives through the broker host's acpmux updating: this daemon holds
/// it, as it holds a plain pipe. Before, a broker pipe was plain and every update of the broker
/// host (a carrier owner every Mac dials) cut every call in flight.
#[test]
fn a_broker_pipe_is_held_here() {
    let broker = json!({"service": crate::hub_carrier::LANE_GH_BROKER_SERVICE});
    let ping = b"{\"op\":\"ping\"}\n";
    let (_, held) = pipe_service(&broker, 0, ping);
    assert!(held, "a broker call is not held across the broker host's update");
    let push = b"{\"op\":\"call\",\"tool\":\"push\"}\n";
    let (service, held) = pipe_service(&broker, 0, push);
    assert!(held, "a bulk broker call is not held across the broker host's update");
    assert_eq!(
        crate::hub_carrier::CircuitLane::of(service),
        crate::hub_carrier::CircuitLane::Bulk,
        "a held bulk broker call rides the cheap circuit"
    );
}

fn consent(required: bool, control: &str) -> Value {
    json!({"consentRequired": required, "consent": {"screen": "none", "control": control}})
}

#[test]
fn a_machine_the_hub_lists_is_named_by_its_host() {
    let machines = vec![
        ("a".repeat(44), "gcp-lane-2".to_owned()),
        ("b".repeat(44), "air".to_owned()),
        ("c".repeat(44), "twice".to_owned()),
        ("d".repeat(44), "Twice".to_owned()),
    ];
    assert_eq!(book_key(&machines, "gcp-lane-2"), Some("a".repeat(44)));
    assert_eq!(book_key(&machines, "AIR"), Some("b".repeat(44)));
    // Two machines listed under one name: neither is picked.
    assert_eq!(book_key(&machines, "twice"), None);
    assert_eq!(book_key(&machines, "nowhere"), None);
}

#[test]
fn no_configured_daemon_admits_nothing() {
    let refused = admit(None, &consent(false, "none"), 7781).unwrap_err();
    assert_eq!(refused.reason, "service.off");
}

#[test]
fn a_joined_machine_needs_control_consent() {
    let refused = admit(Some("127.0.0.1:7781"), &consent(true, "none"), 7781).unwrap_err();
    assert_eq!(refused.reason, crate::machine_record::CONSENT_REQUIRED);
    // An unreadable consent status counts as required and not granted.
    let refused = admit(Some("127.0.0.1:7781"), &json!({}), 7781).unwrap_err();
    assert_eq!(refused.reason, crate::machine_record::CONSENT_REQUIRED);
    let address = admit(Some("127.0.0.1:7781"), &consent(true, "granted"), 7781).unwrap();
    assert_eq!(address, "127.0.0.1:7781".parse().unwrap());
}

#[test]
fn only_the_configured_loopback_port_is_reached() {
    let refused = admit(Some("127.0.0.1:7781"), &consent(false, "none"), 22).unwrap_err();
    assert_eq!(refused.reason, "service.port");
    let refused = admit(Some("10.0.0.5:7781"), &consent(false, "none"), 7781).unwrap_err();
    assert_eq!(refused.reason, "service.misconfigured");
    assert!(admit(Some("[::1]:7781"), &consent(false, "none"), 7781).is_ok());
}

#[test]
fn ssh_is_reached_only_when_its_owner_turned_it_on() {
    // Off (the default): port 22 is refused, and the refusal says how to turn it on.
    let refused =
        admit_with(Some("127.0.0.1:7781"), false, &consent(false, "none"), 22).unwrap_err();
    assert_eq!(refused.reason, "service.port");
    assert!(refused.message.contains("remote_pipe.ssh=true"), "{}", refused.message);
    let refused = admit_with(None, false, &consent(false, "none"), 22).unwrap_err();
    assert_eq!(refused.reason, "service.off");
    // On: loopback sshd, beside the remote daemon, whose own port is unchanged.
    let ssh = admit_with(Some("127.0.0.1:7781"), true, &consent(false, "none"), 22).unwrap();
    assert_eq!(ssh, "127.0.0.1:22".parse().unwrap());
    let daemon = admit_with(Some("127.0.0.1:7781"), true, &consent(false, "none"), 7781).unwrap();
    assert_eq!(daemon, "127.0.0.1:7781".parse().unwrap());
    let refused =
        admit_with(Some("127.0.0.1:7781"), true, &consent(false, "none"), 2222).unwrap_err();
    assert_eq!(refused.reason, "service.port");
    // With no remote daemon at all, ssh alone.
    assert!(admit_with(None, true, &consent(false, "none"), 22).is_ok());
    // A joined machine still needs control consent for ssh.
    let refused = admit_with(None, true, &consent(true, "none"), 22).unwrap_err();
    assert_eq!(refused.reason, crate::machine_record::CONSENT_REQUIRED);
    assert!(admit_with(None, true, &consent(true, "granted"), 22).is_ok());
}

#[test]
fn remote_pipe_ssh_is_set_and_cleared_by_config() {
    let mut config = crate::config::Config::default();
    assert!(!config.remote_pipe.ssh);
    config.set("remote_pipe.ssh", "true").unwrap();
    assert!(config.remote_pipe.ssh);
    let written = serde_json::to_value(&config).unwrap();
    assert_eq!(written.pointer("/remotePipe/ssh"), Some(&json!(true)));
    assert!(config.set("remote-pipe.ssh", "maybe").is_err());
    config.set("remotePipe.ssh", "off").unwrap();
    assert!(!config.remote_pipe.ssh);
    // Off writes nothing: a config that never turned it on is unchanged.
    assert!(serde_json::to_value(&config).unwrap().get("remotePipe").is_none());
}

#[test]
fn config_set_takes_only_a_loopback_address() {
    let mut config = crate::config::Config::default();
    config.set("remote_daemon", "127.0.0.1:7781").unwrap();
    assert_eq!(config.remote_daemon.as_deref(), Some("127.0.0.1:7781"));
    assert!(config.set("remote-daemon", "0.0.0.0:7781").is_err());
    assert!(config.set("remote_daemon", "example.com:7781").is_err());
    config.set("remoteDaemon", "none").unwrap();
    assert_eq!(config.remote_daemon, None);
    // The hub carrier needs no transport: the transport's switch is refused without its
    // static settings (`config/start_check.rs`), and set with them.
    assert!(config.set("transport.wireguard", "true").is_err());
    assert!(!config.transport.wireguard);
    config.transport.wireguard_static = Some(crate::wireguard::StaticConfig {
        listen: "127.0.0.1:0".parse().unwrap(),
        address: "10.77.0.1:4100".parse().unwrap(),
    });
    config.set("transport.wireguard", "true").unwrap();
    assert!(config.transport.wireguard);
    assert!(config.set("transport.wireguard", "maybe").is_err());
}
