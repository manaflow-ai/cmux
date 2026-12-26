//! `cmux --machine NAME workspace list` for another Mac of the person, whole: the shipped
//! command, this machine's acpmux with its hub carrier, a loopback relay, the far carrier with
//! its consent gate, and a second native session daemon behind it. Only the platform's tickets
//! and the far person's stored answer are stand-ins; the gate decides with the daemon's own rule.
#![cfg(unix)]

#[path = "../../acpmux/tests/support/daemon_env.rs"]
mod daemon_env;
mod journey_support;
const HERMETIC: daemon_env::Process = daemon_env::Process::deny();

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::Output;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use acpmux::config::{Config, ProfileSources, StoreMode};
use acpmux::hub::Hub;
use acpmux::hub_carrier::{
    CarrierAnswer, HubCarrier, ServiceRefusal, SessionGate, Tickets, Timings,
};
use acpmux::session_service::{Decision, decide, session_socket};
use base64::Engine as _;
use journey_support::Machine;
use serde_json::{Value, json};

/// The platform's answers: one slot, and the one key each side may meet.
struct FixedTickets {
    relay: String,
    peer: String,
}

#[async_trait::async_trait]
impl Tickets for FixedTickets {
    async fn register(&self) -> Result<CarrierAnswer, String> {
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "slot-studio", "ticket": "open-register",
            "expires_at": 0, "peers": [self.peer],
        }))
        .unwrap())
    }

    async fn connect(&self, peer: &str) -> Result<CarrierAnswer, String> {
        if peer != self.peer {
            return Err("machine.not_found".into());
        }
        Ok(serde_json::from_value(json!({
            "relay": self.relay, "slot": "slot-studio", "ticket": "open-connect",
            "expires_at": 0, "peer_key": peer,
        }))
        .unwrap())
    }
}

/// The far Mac's stored consent, decided as its daemon decides it, and its session socket.
struct FarGate {
    consent: Mutex<Value>,
    socket: PathBuf,
    admitted: Mutex<usize>,
}

#[async_trait::async_trait]
impl SessionGate for FarGate {
    async fn admit(&self, _from: &str) -> Result<PathBuf, ServiceRefusal> {
        let consent = self.consent.lock().unwrap().clone();
        match decide(&consent, Some("user-1"), false) {
            Decision::Admit => {
                *self.admitted.lock().unwrap() += 1;
                session_socket(Some(&self.socket))
            }
            Decision::Refuse { refusal, .. } => Err(refusal),
        }
    }
}

/// The far person's answer about their other machines: none yet, no, or yes.
fn consent(signed_in: &str, answered: bool) -> Value {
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
    let public = x25519_dalek::PublicKey::from(&secret);
    base64::engine::general_purpose::STANDARD.encode(public.as_bytes())
}

/// A machine with its own native session daemon, whose acpmux is the one at `acpmux`.
fn native(root: &Path, name: &str, acpmux: &Path) -> Machine {
    let dir = root.join(name);
    for sub in ["", "home", "acpmux", "state"] {
        fs::create_dir_all(dir.join(sub)).unwrap();
        fs::set_permissions(dir.join(sub), fs::Permissions::from_mode(0o700)).unwrap();
    }
    let config = dir.join("acpmux/config.json");
    fs::write(&config, "{\"harnesses\":{}}").unwrap();
    fs::set_permissions(&config, fs::Permissions::from_mode(0o600)).unwrap();
    let machine = Machine {
        socket: dir.join("mux.sock"),
        session: format!("hub-route-{name}"),
        dir,
        env: vec![
            ("ACPMUX_SOCKET", acpmux.to_string_lossy().into_owned()),
            ("CMUX_APPS_DEFAULT", String::new()),
        ],
    };
    let ensured = machine.server("ensure").output().unwrap();
    assert!(ensured.status.success(), "ensure: {}", String::from_utf8_lossy(&ensured.stderr));
    machine
}

/// The shipped command on `machine`, which names its own daemon by the environment and never by
/// `--socket` (that flag names the daemon itself and turns `--machine` routing off).
async fn cmux(machine: &Machine, args: &[&str]) -> Output {
    let mut command = machine.command();
    command.env("CMUX_TUI_SOCKET", &machine.socket).arg("--json").args(args);
    tokio::task::spawn_blocking(move || command.output().unwrap()).await.unwrap()
}

fn rows(output: &Output) -> Value {
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{}{stderr}", String::from_utf8_lossy(&output.stdout));
    serde_json::from_slice(&output.stdout).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_named_mac_lists_its_own_workspaces_only_while_its_person_allows_it() {
    let _ = HERMETIC;
    let scratch = tempfile::Builder::new().prefix("cn-hr-").tempdir_in("/tmp").unwrap();
    let root = scratch.path().canonicalize().unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();

    let relay = cmux_relay::Relay::new(cmux_relay::RelayConfig {
        allow_open: true,
        ..cmux_relay::RelayConfig::default()
    })
    .unwrap();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("relay+ws://{}", listener.local_addr().unwrap());
    let (listener, router) = relay.server_parts(listener);
    tokio::spawn(async move { drop(axum::serve(listener, router).await) });

    let acpmux = root.join("acp.sock");
    let here = native(&root, "here", &acpmux);
    let far = native(&root, "far", &root.join("absent.sock"));
    rows(&cmux(&far, &["workspace", "create", "--name", "only-on-studio"]).await);

    // The far Mac: its carrier serves its session daemon behind its person's answer.
    let (here_key, far_key) = (random_key(), random_key());
    let timings = Timings {
        control: Duration::from_secs(5),
        handshake: Duration::from_secs(5),
        ..Timings::default()
    };
    let carrier = |peer: &[u8; 32], own: [u8; 32]| {
        let tickets = FixedTickets { relay: url.clone(), peer: public(peer) };
        HubCarrier::new(Arc::new(tickets), own, timings)
    };
    let gate = Arc::new(FarGate {
        consent: Mutex::new(consent("none", false)),
        socket: far.socket.clone(),
        admitted: Mutex::new(0),
    });
    let far_carrier = carrier(&here_key, far_key);
    far_carrier.set_session_gate(gate.clone());
    let nothing = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let _serving = far_carrier.serve(nothing);

    // This Mac: its acpmux, where the hub's book lists the far one as `studio`.
    let file = root.join("hub.json");
    fs::write(&file, "{\"harnesses\":{}}").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let mut config = Config::load_from_with(&file, &ProfileSources::none()).unwrap();
    config.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&config.store, &root).unwrap();
    acpmux::hub::install_build(acpmux_build_id::build());
    let hub = Hub::new(config, store);
    hub.hub_carrier.set(carrier(&far_key, here_key));
    hub.set_mesh_book_machines(BTreeMap::from([(public(&far_key), "studio".to_owned())]));
    let listener = acpmux::server::bind_unix(&acpmux).await.unwrap();
    tokio::spawn(acpmux::server::serve_unix(hub, listener));

    // Not answered yet, then refused: the reason, no row, and the far daemon got no circuit.
    let list = ["--machine", "studio", "workspace", "list"];
    for (answered, code) in
        [(false, "machine.consent_required"), (true, "machine.consent_declined")]
    {
        *gate.consent.lock().unwrap() = consent("none", answered);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(30);
        loop {
            let output = cmux(&here, &list).await;
            let said = [&output.stdout[..], &output.stderr[..]].concat();
            let said = String::from_utf8_lossy(&said);
            assert!(!output.status.success(), "answered {answered}, listed: {said}");
            assert!(!said.contains("only-on-studio"), "{said}");
            if said.contains(code) {
                break;
            }
            // The far carrier registers with the relay in its own time.
            assert!(tokio::time::Instant::now() < deadline, "never {code}: {said}");
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }
    assert_eq!(*gate.admitted.lock().unwrap(), 0);

    // Allowed: the far daemon's own answer, not this machine's.
    *gate.consent.lock().unwrap() = consent("granted", true);
    let listed = rows(&cmux(&here, &list).await);
    assert!(listed.to_string().contains("only-on-studio"), "{listed}");
    assert_eq!(listed, rows(&cmux(&far, &["workspace", "list"]).await));
    let own = rows(&cmux(&here, &["workspace", "list"]).await);
    assert!(!own.to_string().contains("only-on-studio"), "{own}");
    assert!(*gate.admitted.lock().unwrap() > 0);
}
