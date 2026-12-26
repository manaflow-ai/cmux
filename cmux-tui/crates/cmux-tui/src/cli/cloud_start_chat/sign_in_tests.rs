//! `sign_in.rs`: a list the app could not give is its own reason, never "signed out".

use super::super::super::chat_start::{Parsed, Reads, parse, route, route_start};
use super::*;

/// The app that cannot give its list (this build has no such command, the app is closed) says why,
/// for every target that needs the sign-in. Read as "signed out" it sent signed-in people to
/// `cmux login`.
#[test]
fn a_list_the_app_could_not_give_is_its_own_reason_never_signed_out() {
    let catalog = json!([{"id": "machine_vm", "name": "dev", "origin": "cloud", "status": "running",
                          "capabilities": ["terminal", "agent_session"]}]);
    let why = json!({"code": "socket.unreachable", "message": "the app is closed", "details": {}});
    let reads = || Reads {
        catalog: || Ok(catalog.clone()),
        signed_in: || Err(why.clone()),
        cloud_machines: || Err(why.clone()),
        peers: || -> Result<Value, String> { panic!("peers read") },
    };
    for on in ["cloud", "vm", "vm:dev", "machine_vm"] {
        assert_eq!(route(Some(on), reads()), Err(why.clone()), "{on}");
    }
    let words = ["--on", "cloud", "--environment", "staging-db", "go"].map(str::to_owned);
    let Parsed::Run(picked) = parse(&words, None).unwrap() else { panic!("help") };
    assert_eq!(route_start(&picked, reads()), Err(why.clone()));
    // Only the list itself says signed out.
    let account = |signed_in: Value| json!({"account": signed_in, "machines": []});
    assert!(!lists_signed_in(&account(json!({"signed_in": false}))));
    assert!(lists_signed_in(&account(json!({"signed_in": true}))));
}

/// An app with no handler for the Cloud list says what works instead; every other error, another
/// `unavailable` included, keeps its own words.
#[test]
fn only_the_missing_handler_becomes_start_here_then_move() {
    // The answer of a running app, as `cmux cloud list-machines --json` prints it.
    let reason = "This build has no handler for the Cloud action `cloudListMachines`, so it can't \
                  run. Report that action name.";
    let missing = json!({
        "code": "unavailable", "details": {}, "retryable": false,
        "message": format!("cloudListMachines unavailable: {reason}"),
        "data": {"action": "cloudListMachines", "not_run": true, "reason": reason, "state": "rejected"},
    });
    let said = no_cloud_start_here(missing.clone());
    assert_eq!(
        said["message"],
        "This version of cmux can't start a chat in Cloud from the command line yet. Start it \
         here, then run `cmux chat move SESSION_ID --on cloud`."
    );
    assert_eq!((&said["code"], &said["data"]), (&missing["code"], &missing["data"]));
    for other in [
        json!({"code": "unavailable", "message": "the app is not connected"}),
        json!({"code": "unavailable", "message": "not in this context",
               "data": {"action": "cloudListMachines", "requires": ["account"]}}),
        json!({"code": "unavailable", "message": "offline",
               "data": {"action": "cloudListMachines", "reason": "You are offline."}}),
        json!({"code": "timeout", "message": "late", "data": {"action": "cloudListMachines"}}),
        json!({"code": "step.failed", "message": reason}),
    ] {
        assert_eq!(no_cloud_start_here(other.clone()), other);
    }
}
