//! Screen Sharing's Open Terminal and Run Command on a Windows PC, at the carrier (Leo,
//! 2026-11-29: "oh and we should be able to just send commands to the remote machine by default,
//! mac or linux or windows"). Machine A dials Windows machine B naming the cmux-tui session
//! service, over cmux's native relay in process, as `tests/hub_carrier.rs` does on Unix.
//!
//! B's session daemon here is a stand-in on the daemon's own Windows transport (an AF_UNIX socket
//! through `cmux::local_socket`): each line it reads is a command, run in PowerShell in a ConPTY
//! (`cmux-pty`, what cmux-tui's terminals use on Windows), and the terminal's output comes back.
//! B's gate decides as a daemon does (`session_service::decide`, `session_socket`).
//!
//! With nothing granted B refuses with the reason and records one ask naming A; after Not now it
//! refuses with no new ask; after the person's grant A's command runs on B and its output comes
//! back; revoked, the next circuit is refused; with B's daemon gone, refused by name.
#![cfg(windows)]

use std::io::{BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use acpmux::hub_carrier::{CarrierAnswer, CircuitService, HubCarrier, Tickets, Timings};
use base64::Engine;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

struct FixedTickets {
    relay: String,
    peers: Vec<String>,
    asked: AtomicU64,
}

#[async_trait::async_trait]
impl Tickets for FixedTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "own-machine-slot-b", "ticket": "open-register",
            "expires_at": 0, "peers": self.peers,
        }))
        .unwrap())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        self.asked.fetch_add(1, Ordering::Relaxed);
        if !self.peers.iter().any(|k| k == peer) {
            return Err("machine.not_found".into());
        }
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "own-machine-slot-b", "ticket": "open-connect",
            "expires_at": 0, "peer_key": peer,
        }))
        .unwrap())
    }
}

/// What Windows machine B lets a session circuit reach: its consent, decided as its daemon
/// decides it, and its own session socket. Counts the asks it records.
struct WindowsSessionGate {
    consent: std::sync::Mutex<Value>,
    socket: std::sync::Mutex<PathBuf>,
    asks: std::sync::Mutex<Vec<String>>,
}

#[async_trait::async_trait]
impl acpmux::hub_carrier::SessionGate for WindowsSessionGate {
    async fn admit(&self, from: &str) -> Result<PathBuf, acpmux::hub_carrier::ServiceRefusal> {
        use acpmux::session_service::{Decision, decide, session_socket};
        let consent = self.consent.lock().unwrap().clone();
        match decide(&consent, Some("user-1"), false) {
            Decision::Admit => session_socket(Some(&self.socket.lock().unwrap().clone())),
            Decision::Refuse { refusal, ask } => {
                if ask {
                    self.asks.lock().unwrap().push(from.to_owned());
                }
                Err(refusal)
            }
        }
    }

    async fn still_admits(&self) -> bool {
        use acpmux::session_service::{Decision, decide};
        let consent = self.consent.lock().unwrap().clone();
        decide(&consent, Some("user-1"), false) == Decision::Admit
    }
}

fn session_consent(signed_in: &str, answered: bool) -> Value {
    let mut consent = json!({"screen": "none", "control": "none", "signedInMachines": signed_in});
    if answered {
        consent["signedInMachinesAnsweredAt"] = json!("1");
        consent["signedInMachinesUser"] = json!("user-1");
    }
    json!({"consentRequired": true, "consent": consent})
}

fn random_key() -> [u8; 32] {
    let mut key = [0u8; 32];
    getrandom::fill(&mut key).unwrap();
    key
}

fn public(key: &[u8; 32]) -> String {
    let secret = x25519_dalek::StaticSecret::from(*key);
    base64::engine::general_purpose::STANDARD
        .encode(x25519_dalek::PublicKey::from(&secret).as_bytes())
}

/// The shell a Windows terminal opens (cmux-tui-platform's `default_shell`: pwsh, then
/// Windows PowerShell, then cmd).
fn windows_shell() -> String {
    for name in ["pwsh.exe", "powershell.exe"] {
        if std::process::Command::new(name)
            .args(["-NoProfile", "-Command", "exit 0"])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .is_ok_and(|s| s.success())
        {
            return name.to_owned();
        }
    }
    panic!("no PowerShell on this Windows machine");
}

/// Runs `command` in a ConPTY PowerShell and returns everything the terminal printed.
fn run_in_conpty(shell: &str, command: &str) -> String {
    let pair =
        cmux_pty::open(cmux_pty::PtySize { rows: 30, cols: 120, pixel_width: 0, pixel_height: 0 })
            .expect("a ConPTY");
    let mut cmd = cmux_pty::PtyCommand::new(shell);
    cmd.args(["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", command]);
    let spawned = pair.spawn(cmd).expect("PowerShell in the ConPTY");
    let mut reader = spawned.master.try_clone_reader().expect("the terminal's output");
    let mut writer = spawned.master.take_writer().expect("the terminal's input");
    let mut child = spawned.child;
    let output = Arc::new(std::sync::Mutex::new(Vec::new()));
    let sink = Arc::clone(&output);
    let pump = std::thread::spawn(move || {
        let mut buf = [0u8; 4096];
        let mut answered = false;
        while let Ok(n) = reader.read(&mut buf) {
            if n == 0 {
                break;
            }
            let mut seen = sink.lock().unwrap();
            seen.extend_from_slice(&buf[..n]);
            // portable-pty's PSEUDOCONSOLE_INHERIT_CURSOR asks the terminal for the cursor first,
            // and ConPTY shows nothing until it is answered; answer as a terminal would.
            if !answered && seen.windows(4).any(|w| w == b"\x1b[6n") {
                answered = writer.write_all(b"\x1b[1;1R").and_then(|()| writer.flush()).is_ok();
            }
        }
    });
    // A bound, so a stuck shell fails the test with its output instead of hanging it.
    let deadline = Instant::now() + Duration::from_secs(45);
    while child.try_wait().ok().flatten().is_none() {
        if Instant::now() > deadline {
            let _ = child.kill();
            let seen = String::from_utf8_lossy(&output.lock().unwrap()).escape_debug().to_string();
            panic!("PowerShell still ran after 45 s: {seen}");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    // ConPTY keeps its output pipe open until its master is closed.
    drop(spawned.master);
    let _ = pump.join();
    let bytes = output.lock().unwrap().clone();
    String::from_utf8_lossy(&bytes).into_owned()
}

/// B's session daemon stand-in: each line is a command, run in a ConPTY PowerShell; its output
/// comes back, then a line `END`.
fn serve_commands(socket: PathBuf, shell: String) -> std::thread::JoinHandle<()> {
    let listener = cmux::local_socket::listen_explicit(&socket).expect("the daemon's socket");
    std::thread::spawn(move || {
        while let Ok(stream) = listener.accept() {
            let shell = shell.clone();
            std::thread::spawn(move || {
                let mut writer = stream.try_clone().unwrap();
                for line in BufReader::new(stream).lines() {
                    let Ok(command) = line else { return };
                    let out = run_in_conpty(&shell, &command);
                    if writer.write_all(out.as_bytes()).is_err()
                        || writer.write_all(b"\nEND\n").is_err()
                    {
                        return;
                    }
                }
            });
        }
    })
}

async fn read_until_end(circuit: &mut acpmux::hub_carrier::HubStream) -> String {
    let mut got = Vec::new();
    let mut buf = [0u8; 4096];
    while !String::from_utf8_lossy(&got).contains("\nEND\n") {
        let n = tokio::time::timeout(Duration::from_secs(60), circuit.read(&mut buf))
            .await
            .expect("the command's output within a minute")
            .expect("the circuit's bytes");
        assert!(n > 0, "the circuit ended before END: {}", String::from_utf8_lossy(&got));
        got.extend_from_slice(&buf[..n]);
    }
    String::from_utf8_lossy(&got).into_owned()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_windows_pc_runs_a_command_for_another_of_its_persons_machines_only_with_consent() {
    let relay_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let relay_address = relay_listener.local_addr().unwrap();
    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let (relay_listener, router) = relay.server_parts(relay_listener);
    tokio::spawn(async move {
        let _ = axum::serve(relay_listener, router).await;
    });
    let route = format!("relay+ws://{relay_address}");

    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("cmux-tui.sock");
    let shell = windows_shell();
    let _daemon = serve_commands(socket.clone(), shell.clone());

    let (key_a, key_b) = (random_key(), random_key());
    let fast = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier_b = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route.clone(),
            peers: vec![public(&key_a)],
            asked: AtomicU64::new(0),
        }),
        key_b,
        fast,
    );
    let gate = Arc::new(WindowsSessionGate {
        consent: std::sync::Mutex::new(session_consent("none", false)),
        socket: std::sync::Mutex::new(socket.clone()),
        asks: Default::default(),
    });
    carrier_b.set_session_gate(gate.clone());
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = carrier_b.serve(nothing);
    let carrier_a = HubCarrier::new(
        Arc::new(FixedTickets {
            relay: route,
            peers: vec![public(&key_b)],
            asked: AtomicU64::new(0),
        }),
        key_a,
        fast,
    );
    let b = public(&key_b);

    // Nothing granted: refused with the reason, one ask naming A.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
    let refused = loop {
        match carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await {
            Ok(_) => panic!("a session circuit was admitted with nothing granted"),
            Err(e) if e.contains("consent_required") => break e,
            Err(e) => {
                assert!(tokio::time::Instant::now() < deadline, "B never answered: {e}");
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    };
    assert!(refused.contains("allow workspaces"), "{refused}");
    assert_eq!(*gate.asks.lock().unwrap(), vec![public(&key_a)], "one ask, naming A");

    // Not now: refused, and no new ask.
    *gate.consent.lock().unwrap() = session_consent("none", true);
    let refused = carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.unwrap_err();
    assert!(refused.contains("consent_declined"), "{refused}");
    assert_eq!(gate.asks.lock().unwrap().len(), 1, "asked once");

    // The person's grant: A's command runs on B in PowerShell, and its output comes back.
    *gate.consent.lock().unwrap() = session_consent("granted", true);
    let mut times = Vec::new();
    for round in 0..5 {
        let started = Instant::now();
        let mut circuit = carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.unwrap();
        circuit
            .write_all(
                format!("Write-Output \"cmux-on-windows-{round} $($PSVersionTable.PSEdition)\"\n")
                    .as_bytes(),
            )
            .await
            .unwrap();
        let out = read_until_end(&mut circuit).await;
        times.push(started.elapsed());
        assert!(
            out.contains(&format!("cmux-on-windows-{round}")),
            "the command's output came back: {out}"
        );
        let _ = circuit.shutdown().await;
    }
    times.sort();
    println!(
        "WINDOWS_SESSION_CIRCUIT shell={shell} dial_to_output_ms p50={} max={} runs={}",
        times[times.len() / 2].as_millis(),
        times[times.len() - 1].as_millis(),
        times.len()
    );

    // Revoked on B: refused again.
    *gate.consent.lock().unwrap() = session_consent("none", true);
    assert!(carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.is_err());

    // B's daemon gone: refused by name, never a hang.
    *gate.consent.lock().unwrap() = session_consent("granted", true);
    let gone = dir.path().join("gone.sock");
    *gate.socket.lock().unwrap() = gone;
    let refused = carrier_a.dial_service(&b, CircuitService::CmuxTuiSession).await.unwrap_err();
    assert!(refused.contains("service.unreachable"), "{refused}");
}
