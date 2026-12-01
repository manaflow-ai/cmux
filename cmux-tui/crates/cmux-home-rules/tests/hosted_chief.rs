//! hosted_chief.*: the server reach plan's parsers and selection and the card's machine target, with
//! the cases `ServerReachPlan` and `HomeChiefSettingsView` had in Swift.

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("hosted_chief.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

#[test]
fn link_show_needs_a_running_link_and_an_absolute_socket() {
    let socket = |text: &str| op("linkShow", json!({ "text": text }))["socket"].clone();
    assert_eq!(socket(r#"{"running":true,"socket":"/tmp/link.sock"}"#), json!("/tmp/link.sock"));
    assert_eq!(socket(r#"{"running":false,"socket":"/tmp/link.sock"}"#), Value::Null);
    assert_eq!(socket(r#"{"running":true,"socket":"link.sock"}"#), Value::Null);
    assert_eq!(socket(r#"{"running":true}"#), Value::Null);
    assert_eq!(socket("[1]"), Value::Null);
    assert_eq!(socket("not json"), Value::Null);
}

#[test]
fn peer_list_is_the_set_of_installs() {
    let installs = |text: &str| op("peerList", json!({ "text": text }))["installs"].clone();
    assert_eq!(
        installs(r#"{"peers":[{"install":"b"},{"install":"a"},{"name":"x"},{"install":"a"}]}"#),
        json!(["a", "b"])
    );
    assert_eq!(installs("{}"), json!([]));
    assert_eq!(installs("nope"), json!([]));
}

#[test]
fn peers_file_must_be_absolute() {
    let file = |text: &str| op("peersFile", json!({ "text": text }))["peersFile"].clone();
    assert_eq!(file(r#"{"peers_file":"/s/link/peers.json"}"#), json!("/s/link/peers.json"));
    assert_eq!(file(r#"{"peers_file":"peers.json"}"#), Value::Null);
    assert_eq!(file("{}"), Value::Null);
}

#[test]
fn registration_file_sits_beside_the_state_directory() {
    let file = |peers: &str| op("registrationFile", json!({ "peersFile": peers }))["file"].clone();
    assert_eq!(file("/s/link/peers.json"), json!("/s/link.json"));
    assert_eq!(file("/a/b/c/peers.json"), json!("/a/b/link.json"));
    assert_eq!(file("/peers.json"), json!("/link.json"));
}

#[test]
fn link_peers_gathers_the_link_and_its_watched_files() {
    let reply = op(
        "linkPeers",
        json!({
            "show": r#"{"running":true,"socket":"/t/l.sock","peers_file":"/s/link/peers.json","install":"mac"}"#,
            "peers": r#"{"peers":[{"install":"x"}]}"#,
        }),
    );
    assert_eq!(
        reply["peers"],
        json!({
            "socket": "/t/l.sock",
            "installs": ["x"],
            "peersFile": "/s/link/peers.json",
            "install": "mac",
            "registrationFile": "/s/link.json",
            "watchedFiles": ["/s/link/peers.json", "/s/link.json"],
        })
    );
    let bare = op("linkPeers", json!({ "show": r#"{"running":false,"install":""}"# }));
    assert_eq!(
        bare["peers"],
        json!({"socket": null, "installs": [], "peersFile": null, "install": null,
               "registrationFile": null, "watchedFiles": []})
    );
    assert_eq!(op("linkPeers", json!({ "show": "[]" }))["peers"], Value::Null);
}

#[test]
fn link_setup_file_follows_the_state_directory() {
    let file = |state: Value| {
        op("defaultLinkSetupFile", json!({ "stateDir": state, "home": "/Users/me" }))["file"]
            .clone()
    };
    assert_eq!(file(json!("/custom/state")), json!("/custom/state/link/config.json"));
    assert_eq!(file(json!("/custom/state/")), json!("/custom/state/link/config.json"));
    assert_eq!(
        file(Value::Null),
        json!("/Users/me/Library/Application Support/cmux-tui/sessions/link/config.json")
    );
    assert_eq!(file(json!("")), file(Value::Null), "an empty variable is unset");
}

#[test]
fn hosts_page_keeps_the_rows_that_have_an_id_and_a_name() {
    let page = op(
        "hostsPage",
        json!({"value": {
            "hosts": [
                {"id": "h1", "name": "Mini", "kind": "server"},
                {"id": "h2"},
                {"id": "h3", "name": "Phone", "kind": "device"},
                {"id": "h4", "name": "Bare"},
                7
            ],
            "next_cursor": "c2"
        }}),
    );
    assert_eq!(
        page["page"],
        json!({"hosts": [
            {"host": "h1", "name": "Mini", "kind": "server"},
            {"host": "h3", "name": "Phone", "kind": "device"},
            {"host": "h4", "name": "Bare", "kind": null},
        ], "next": "c2"})
    );
    assert_eq!(
        op("hostsPage", json!({"value": {"hosts": []}}))["page"],
        json!({"hosts": [], "next": null})
    );
    assert_eq!(op("hostsPage", json!({"value": {"rows": []}}))["page"], Value::Null);
    assert_eq!(op("hostsPage", json!({"value": [1]}))["page"], Value::Null);
    assert_eq!(op("hostsPage", json!({}))["page"], Value::Null);
}

#[test]
fn plan_hosts_picks_each_paired_non_device_host_once() {
    let chief =
        |host: &str, install: &str| json!({"brainPlace": {"host": host, "install": install}});
    let reply = op(
        "planHosts",
        json!({
            "chiefs": [chief("a", "i1"), json!({}), chief("a", "i2"), chief("phone", "i3"),
                       chief("gone", "i4"), chief("b", "i5")],
            "hosts": [{"host": "a"}, {"host": "phone", "kind": "device"}, {"host": "b", "kind": "server"},
                      {"host": "a", "kind": "device"}],
        }),
    );
    assert_eq!(
        reply["hosts"],
        json!([{"host": "a", "install": "i1"}, {"host": "b", "install": "i5"}])
    );
    assert_eq!(op("planHosts", json!({}))["hosts"], json!([]));
}

#[test]
fn attached_machine_is_the_id_after_the_prefix() {
    let machine =
        |computer: Value| op("attachedMachine", json!({ "computer": computer }))["machine"].clone();
    assert_eq!(machine(json!("machine:m-1")), json!("m-1"));
    assert_eq!(machine(json!("machine:")), json!(""));
    assert_eq!(machine(json!("none")), Value::Null);
    assert_eq!(machine(Value::Null), Value::Null);
}

#[test]
fn the_area_lists_its_ops() {
    let names = cmux_home_rules::ops::op_names();
    assert!(names.iter().any(|n| n == "hosted_chief.planHosts"));
}
