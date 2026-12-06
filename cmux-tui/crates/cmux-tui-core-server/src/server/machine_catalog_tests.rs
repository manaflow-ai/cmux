//! The existing machine API projects only the verified local app's admitted
//! remote routes, and its publication expires with that exact connection.

use crate::server::MuxControlClientsExt as _;
use super::super::*;
use cmux_tui_core::{Actor, ResourceMachineRequest, ResourceSelectors};
use serde_json::{Value, json};

#[path = "machine_catalog_reader_tests.rs"]
mod reader_tests;

#[path = "machine_identity_reader_tests.rs"]
mod identity_reader_tests;

#[path = "machine_catalog_scale_tests.rs"]
mod scale_tests;

struct Publisher {
    client: u64,
    writer: MessageWriter,
    outbound: Arc<BoundedOutbound>,
    scheduler: Arc<ConnectionSurfaceScheduler>,
}

impl Publisher {
    fn new(mux: &Arc<Mux>, transport: ClientTransport, verified: bool) -> Self {
        let outbound = Arc::new(BoundedOutbound::default());
        let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
        let client = mux.control_clients().register(transport, writer.clone());
        origin_gate::set_role_for_test(mux, client, "main");
        origin_gate::set_peer_key_for_test(mux, client, "token:100.1");
        origin_gate::set_verified_app_for_test(mux, client, verified);
        Self {
            client,
            writer,
            outbound,
            scheduler: Arc::new(ConnectionSurfaceScheduler::new(
                mux.surface_operation_admission.clone(),
            )),
        }
    }

    fn send(&self, mux: &Arc<Mux>, sequence: u64, records: Value) -> Value {
        self.frame(
            mux,
            json!({"id":1,"cmd":"machine-catalog-publish",
            "expected_machine_id":mux.machine_public_id,"sequence":sequence,"machines":records}),
        )
    }

    fn frame(&self, mux: &Arc<Mux>, frame: Value) -> Value {
        assert!(handle_connection_message(
            mux,
            self.client,
            &frame.to_string(),
            &self.writer,
            &self.scheduler
        ));
        serde_json::from_str(&self.outbound.try_pop().expect("one synchronous publication reply"))
            .unwrap()
    }
}

fn mux() -> Arc<Mux> {
    Mux::new_for_test("catalog-owner", cmux_tui_core::SurfaceOptions::default())
}

fn remote() -> Value {
    let owner = Mux::new_for_test("remote-owner", cmux_tui_core::SurfaceOptions::default());
    json!({"id":owner.machine_public_id,"name":"build server","origin":"ssh","status":"running",
           "platform":{"os":"linux","arch":"aarch64"},"capabilities":["terminal","agent_session"]})
}

fn dispatch(
    mux: &Arc<Mux>,
    operation: ResourceOperation,
    machine: Option<&str>,
) -> Result<Value, ResourceError> {
    mux.resource_machine_service().dispatch(&ResourceMachineRequest {
        operation,
        selectors: ResourceSelectors { machine: machine.map(str::to_owned), ..Default::default() },
        fields: if matches!(
            operation,
            ResourceOperation::MachineList | ResourceOperation::MachineGet
        ) {
            serde_json::from_value(json!({"catalog":true})).unwrap()
        } else {
            Default::default()
        },
        idempotency_key: None,
        actor: Actor::local_user(),
    })
}

#[test]
fn cmux_next_machine_catalog_publishes_into_the_existing_machine_api() {
    let mux = mux();
    let publisher = Publisher::new(&mux, ClientTransport::Unix, true);
    let remote = remote();
    let reply = publisher.send(&mux, 1, json!([remote]));
    assert_eq!(reply["ok"], true, "a verified publication must be admitted: {reply}");
    let listed = dispatch(&mux, ResourceOperation::MachineList, None).unwrap();
    assert_eq!(listed.as_array().unwrap().len(), 2);
    assert_eq!(listed[0]["id"], json!(mux.machine_public_id));
    assert_eq!(listed[1]["id"], remote["id"]);
    assert_eq!(listed[1]["platform"], remote["platform"]);
    assert_eq!(listed[1]["capabilities"], remote["capabilities"]);
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineGet, remote["id"].as_str()).unwrap(),
        listed[1]
    );
    assert_eq!(dispatch(&mux, ResourceOperation::MachineGet, Some("current")).unwrap(), listed[0]);
}

#[test]
fn cmux_next_machine_catalog_refuses_stale_replacements_and_local_impersonation() {
    let mux = mux();
    let publisher = Publisher::new(&mux, ClientTransport::Unix, true);
    let record = remote();
    assert_eq!(publisher.send(&mux, 3, json!([record]))["ok"], true);
    let before = dispatch(&mux, ResourceOperation::MachineList, None).unwrap();
    assert_eq!(publisher.send(&mux, 2, json!([]))["error_code"], "machine_catalog.stale");
    assert_eq!(publisher.send(&mux, 3, json!([]))["error_code"], "machine_catalog.stale");
    assert_eq!(publisher.send(&mux, 3, json!([record]))["ok"], true, "exact replay is harmless");
    let mut impostor = record.clone();
    impostor["id"] = json!(mux.machine_public_id);
    assert_eq!(
        publisher.send(&mux, 4, json!([impostor]))["error_code"],
        "machine_catalog.bad_request"
    );
    assert_eq!(
        publisher.send(&mux, 4, json!([record, record]))["error_code"],
        "machine_catalog.bad_request"
    );
    assert_eq!(dispatch(&mux, ResourceOperation::MachineList, None).unwrap(), before);
    assert_eq!(publisher.send(&mux, 4, json!([]))["ok"], true);
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineList, None).unwrap().as_array().unwrap().len(),
        1
    );
}

#[test]
fn cmux_next_machine_catalog_is_exclusive_and_expires_on_disconnect() {
    let mux = mux();
    let first = Publisher::new(&mux, ClientTransport::Unix, true);
    let second = Publisher::new(&mux, ClientTransport::Unix, true);
    assert_eq!(first.send(&mux, 1, json!([remote()]))["ok"], true);
    assert_eq!(second.send(&mux, 1, json!([]))["error_code"], "machine_catalog.taken");
    assert!(mux.control_clients().remove(first.client).is_some());
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineList, None).unwrap().as_array().unwrap().len(),
        1
    );
    assert_eq!(second.send(&mux, 1, json!([remote()]))["ok"], true);
    // A removed client is classified as remote by the outer dispatcher;
    // its default-deny gate rejects before the publication handler.
    assert_eq!(first.send(&mux, 9, json!([remote()]))["error_code"], "remote_denied");
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineList, None).unwrap().as_array().unwrap().len(),
        2
    );
}

#[test]
fn cmux_next_machine_catalog_untrusted_and_nonlocal_carriers_cannot_publish() {
    let mux = mux();
    for (transport, verified) in [
        (ClientTransport::Unix, false),
        (ClientTransport::WebSocket, true),
        (ClientTransport::Remote, true),
    ] {
        let client = Publisher::new(&mux, transport, verified);
        assert_eq!(client.send(&mux, 1, json!([remote()]))["ok"], false);
    }
    let publisher = Publisher::new(&mux, ClientTransport::Unix, true);
    let response = publisher.frame(
        &mux,
        json!({"id":1,"cmd":"machine-catalog-publish",
        "expected_machine_id":remote()["id"],"sequence":1,"machines":[]}),
    );
    assert_eq!(response["error_code"], "machine_catalog.owner_mismatch");
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineList, None).unwrap().as_array().unwrap().len(),
        1
    );
}

#[test]
fn cmux_next_machine_catalog_rejects_sensitive_or_unbounded_metadata_atomically() {
    let mux = mux();
    let publisher = Publisher::new(&mux, ClientTransport::Unix, true);
    let record = remote();
    assert_eq!(publisher.send(&mux, 1, json!([record]))["ok"], true);
    let before = dispatch(&mux, ResourceOperation::MachineList, None).unwrap();
    for (key, value) in [
        ("path", json!("/private/data")),
        ("command", json!("echo bad")),
        ("name", json!("line\nfeed")),
        ("capabilities", json!(["bad/name"])),
        ("id", json!("local")),
        ("platform", json!({"os":"../../bad"})),
    ] {
        let mut invalid = record.clone();
        invalid[key] = value;
        assert_eq!(
            publisher.send(&mux, 2, json!([invalid]))["error_code"],
            "machine_catalog.bad_request",
            "field {key}"
        );
        assert_eq!(dispatch(&mux, ResourceOperation::MachineList, None).unwrap(), before);
    }
    assert_eq!(
        publisher.send(&mux, 2, json!(vec![record; 257]))["error_code"],
        "machine_catalog.bad_request"
    );
}

#[test]
fn cmux_next_machine_catalog_default_owner_stays_local_without_a_publisher() {
    let mux = mux();
    let listed = dispatch(&mux, ResourceOperation::MachineList, None).unwrap();
    assert_eq!(listed.as_array().unwrap().len(), 1);
    assert_eq!(listed[0]["id"], json!(mux.machine_public_id));
    assert!(dispatch(&mux, ResourceOperation::MachineGet, remote()["id"].as_str()).is_err());
}

#[test]
fn cmux_next_machine_catalog_never_confers_session_or_agent_execution_authority() {
    let mux = mux();
    let publisher = Publisher::new(&mux, ClientTransport::Unix, true);
    let record = remote();
    assert_eq!(publisher.send(&mux, 1, json!([record]))["ok"], true);
    assert!(dispatch(&mux, ResourceOperation::SessionList, record["id"].as_str()).is_err());
    assert_eq!(
        dispatch(&mux, ResourceOperation::SessionList, Some("current"))
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        1
    );
    mux.bind_conversation_principal(publisher.client, "agent:catalog-test".to_owned()).unwrap();
    assert_eq!(publisher.send(&mux, 2, json!([]))["error_code"], "machine_catalog.not_trusted");
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineList, None).unwrap().as_array().unwrap().len(),
        1
    );
}

#[test]
fn cmux_next_machine_catalog_owner_metadata_withdraws_with_verified_app_authority() {
    let mux = mux();
    let publisher = Publisher::new(&mux, ClientTransport::Unix, true);
    assert_eq!(publisher.send(&mux, 1, json!([remote()]))["ok"], true);
    origin_gate::set_verified_app_for_test(&mux, publisher.client, false);
    assert_eq!(
        dispatch(&mux, ResourceOperation::MachineList, None).unwrap().as_array().unwrap().len(),
        1
    );
    assert_eq!(publisher.send(&mux, 2, json!([]))["error_code"], "machine_catalog.not_trusted");
}

/// A session list row names its journal head (`session-journal.md`, "Session
/// list rows"), so a viewer can tell a row that ran ahead of its body.
#[test]
fn session_list_rows_carry_the_journal_head_sequence() {
    let mux = mux();
    let head_of = |row: &Value| row["extra"]["journal_head_sequence"].as_str().unwrap().to_owned();
    let listed = dispatch(&mux, ResourceOperation::SessionList, Some("current")).unwrap();
    assert_eq!(head_of(&listed[0]), mux.session_journal_head().unwrap().to_string());
    let before = mux.session_journal_head().unwrap();
    mux.new_workspace(None, None).unwrap();
    let after = mux.session_journal_head().unwrap();
    assert!(after > before, "a new workspace appends journal records");
    let listed = dispatch(&mux, ResourceOperation::SessionList, Some("current")).unwrap();
    assert_eq!(head_of(&listed[0]), after.to_string());
    mux.shutdown();
}
