//! A machine the platform states is target only (a Cloud machine, a guest of a host, a server
//! joined so): the person's Macs reach it, and it reaches none of them, whatever they allow.

use acpmux::hub_carrier::{MachineCallGate, TransferGate};

use super::*;

const EVERY_SERVICE: [CircuitService; 13] = [
    CircuitService::CmuxTuiSession,
    CircuitService::MachineCall,
    CircuitService::TransferSource,
    CircuitService::Acpmux,
    CircuitService::Echo,
    CircuitService::Consent,
    CircuitService::CmuxTui { port: 22 },
    CircuitService::CmuxTuiResume { port: 22 },
    CircuitService::LaneGhBroker,
    CircuitService::LaneGhBrokerResume { bulk: false },
    CircuitService::LaneGhBrokerResume { bulk: true },
    CircuitService::IrohAddr,
    CircuitService::DirectOffer,
];

/// A Mac whose person turned "Your other Macs" on, decided as its daemon decides it. It takes
/// any move, so that only the circuit's admission can refuse one.
struct OtherMacsOn {
    socket: PathBuf,
}

fn granted() -> serde_json::Value {
    json!({"consentRequired": true, "consent": {
        "screen": "none", "control": "none", "signedInMachines": "granted",
        "signedInMachinesAnsweredAt": "1", "signedInMachinesUser": "user-1",
    }})
}

#[async_trait::async_trait]
impl SessionGate for OtherMacsOn {
    async fn admit(&self, _from: &str) -> Result<PathBuf, ServiceRefusal> {
        use acpmux::session_service::{Decision, decide, session_socket};
        match decide(&granted(), Some("user-1"), false) {
            Decision::Admit => session_socket(Some(&self.socket)),
            Decision::Refuse { refusal, .. } => Err(refusal),
        }
    }

    async fn still_admits(&self) -> bool {
        true
    }
}

#[async_trait::async_trait]
impl MachineCallGate for OtherMacsOn {
    async fn open(&self, _from: &str) -> Result<HubStream, ServiceRefusal> {
        use acpmux::machine_call_service::{decide, serve};
        decide(&granted(), Some("user-1")).map_err(|(refusal, _)| refusal)?;
        let (near, far) = tokio::io::duplex(64 * 1024);
        tokio::spawn(serve(far, |method, _| async move { Ok(json!({"ran": method})) }));
        Ok(near)
    }
}

#[async_trait::async_trait]
impl TransferGate for OtherMacsOn {
    async fn admit(&self, _from: &str) -> Result<(), ServiceRefusal> {
        Ok(())
    }

    async fn serve(&self, _from: String, io: tokio::io::DuplexStream) {
        let (read, write) = tokio::io::split(io);
        echo(read, write).await;
    }
}

/// B as a Mac with "Your other Macs" on, and `mac`, another Mac of the person that B lets in.
async fn mac_with_other_macs_on(lapse: Duration) -> (World, Arc<HubCarrier>) {
    let world = world(lapse).await;
    let gate = Arc::new(OtherMacsOn { socket: world.consent.socket.clone() });
    world.b.set_session_gate(gate.clone());
    world.b.set_machine_call_gate(gate.clone());
    world.b.set_transfer_gate(gate);
    let key = random_key();
    world.platform.machines.lock().unwrap().push(public(&key));
    let mac = world.machine(key);
    (world, mac)
}

/// The services of B that `from` reached, and what the others answered.
async fn reached(world: &World, from: &HubCarrier) -> (Vec<CircuitService>, Vec<String>) {
    let (mut reached, mut refused) = (Vec::new(), Vec::new());
    for service in EVERY_SERVICE {
        match from.dial_service(&world.b_id, service).await {
            // The acpmux listener's plain circuit has no answer to its dial: only what it
            // carries tells.
            Ok(mut circuit) => {
                if service != CircuitService::Acpmux || carries(&mut circuit).await {
                    reached.push(service);
                }
            }
            Err(e) => refused.push(e),
        }
    }
    (reached, refused)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_target_only_machine_reaches_no_service_of_a_mac_that_lets_the_others_in() {
    for (kept, direct) in [(true, false), (false, false), (true, true)] {
        let (world, mac) = mac_with_other_macs_on(LONG).await;
        world.b.serve_kept_circuits(kept);
        let cloud = public(&world.key_a);
        // Listed both ways, as when its key is registered twice or a list is from before.
        world.platform.targets.lock().unwrap().push(cloud);
        let mut session = world.first(&mac, CircuitService::CmuxTuiSession).await;
        assert!(carries(&mut session).await, "kept={kept}: the person's own Mac got no session");

        let a = world.machine(world.key_a);
        // On a direct connection too, which needs no ticket from the platform.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let listening = world.b.serve_direct(listener);
        if direct {
            a.set_direct_route(&world.b_id, address);
        }
        let (reached, refused) = reached(&world, &a).await;
        assert!(reached.is_empty(), "kept={kept}, direct={direct}: it reached {reached:?}");
        for refusal in refused {
            assert!(refusal.contains("machine.target_only"), "kept={kept}: {refusal}");
        }
        assert!(carries(&mut session).await, "kept={kept}: the person's own Mac lost its session");
        listening.abort();
    }
}

/// Also through a list from before, a time without an answer, and an older platform's answer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_machine_that_becomes_target_only_loses_its_circuits_and_stays_out() {
    for kept in [true, false] {
        let (world, _mac) = mac_with_other_macs_on(Duration::from_secs(5)).await;
        world.b.serve_kept_circuits(kept);
        let a = world.machine(world.key_a);
        let mut circuits = Vec::new();
        for service in [CircuitService::CmuxTuiSession, CircuitService::Echo] {
            circuits.push(world.first(&a, service).await);
        }
        world.platform.targets.lock().unwrap().push(public(&world.key_a));
        for circuit in &mut circuits {
            let took = ends(circuit, Duration::from_secs(8)).await;
            assert!(took.is_some(), "kept={kept}: a target-only machine kept its circuit");
        }
        let stays_out = async |when: &str| {
            let (reached, _) = reached(&world, &world.machine(world.key_a)).await;
            assert!(reached.is_empty(), "kept={kept}, {when}: it reached {reached:?}");
        };
        stays_out("stated").await;
        world.platform.down.store(true, Ordering::SeqCst);
        stays_out("no answer").await;
        world.platform.down.store(false, Ordering::SeqCst);
        world.platform.targets.lock().unwrap().clear();
        stays_out("an answer that states nothing").await;
    }
}

/// The other direction is as before: a Mac keeps its circuits to a target-only machine.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_mac_reaches_a_target_only_machine_and_keeps_its_circuits() {
    let world = world(Duration::from_secs(5)).await;
    let mac = world.machine(world.key_a);
    let mut circuit = world.first(&mac, CircuitService::CmuxTuiSession).await;
    // The platform names a target-only machine apart from the machines that may call.
    world.platform.machines.lock().unwrap().retain(|machine| *machine != world.b_id);
    world.platform.targets.lock().unwrap().push(world.b_id.clone());
    assert_eq!(ends(&mut circuit, Duration::from_secs(8)).await, None, "the Mac lost its circuit");
    assert!(carries(&mut circuit).await);
    let again = world.machine(world.key_a);
    let mut again = again.dial_service(&world.b_id, CircuitService::CmuxTuiSession).await.unwrap();
    assert!(carries(&mut again).await);
}
