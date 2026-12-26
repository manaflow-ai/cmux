use std::cell::RefCell;

use serde_json::{Value, json};

use super::super::known_names::KnownNames;
use super::{decide, macs_named};
use crate::remote_cli::Refusal;

type Answer = Result<Value, Refusal>;

fn row(id: &str, host: &str) -> Value {
    json!({"host": host, "daemonId": id, "via": "hub", "route": "unix",
           "socket": format!("/run/{id}"), "state": "ready", "refusal": null})
}

fn routes() -> Value {
    let mut studio = row("key-studio", "studio");
    studio["savedAs"] = json!(["old-studio"]);
    json!({"carrier": true, "machines": [studio, row("k1", "twin"), row("k2", "twin")]})
}

fn account() -> Result<Vec<Value>, String> {
    let joined = |id: &str, name: &str, key: &str, state: &str| json!({"kind": "joined", "id": id, "name": name, "meshPeerId": key, "state": state});
    Ok(vec![
        joined("m_1", "My Studio", "key-studio", "online"),
        joined("m_2", "laptop", "key-asleep", "offline"),
        joined("m_3", "sold", "key-sold", "revoked"),
    ])
}

/// `decide`, with every acpmux call it made.
fn ask(selector: &str, probe: Answer) -> (Option<Result<(String, String), Value>>, Vec<String>) {
    let calls = RefCell::new(Vec::new());
    let call = |method: &str, params: Value| {
        calls.borrow_mut().push(format!("{method} {params}"));
        if method.ends_with("probe") { probe.clone() } else { Ok(routes()) }
    };
    let dir = tempfile::tempdir().unwrap();
    let found = decide(selector, call, account, &KnownNames::at(dir.path()));
    (found, calls.into_inner())
}

/// `cmux --machine studio terminal list` answered `selector.not_found`: the local daemon knows
/// only its own machine. Each name `cmux machine list` shows for a Mac reaches that Mac's route.
#[test]
fn a_mac_by_id_or_name_goes_to_its_route_after_it_admits_a_circuit() {
    for selector in
        ["studio", "STUDIO", "key-studio", "old-studio", "My Studio", "m_1", "joined:m_1"]
    {
        let (found, calls) = ask(selector, Ok(json!({"ok": true})));
        assert_eq!(
            found,
            Some(Ok(("key-studio".into(), "/run/key-studio".into()))),
            "{selector}: {calls:?}"
        );
        assert_eq!(
            calls.last().map(String::as_str),
            Some(r#"_acpmux/machine_route_probe {"daemonId":"key-studio"}"#),
            "the target answers before anything is sent"
        );
    }
}

/// The far Mac's person decides. No socket is given for a refusal, whatever its reason.
#[test]
fn a_refusal_of_the_target_is_the_answer() {
    for (reason, code, retryable) in [
        ("consent_required", "machine.consent_required", true),
        ("consent_declined", "machine.consent_declined", false),
        ("machine.unlisted", "machine.refused", true),
    ] {
        let (found, _) = ask("studio", Err(Refusal::new(reason, "not allowed there")));
        let Some(Err(error)) = found else { panic!("{reason}: {found:?}") };
        assert_eq!((&error["code"], &error["retryable"]), (&json!(code), &json!(retryable)));
        assert_eq!(error["details"]["reason"], reason);
        assert!(error["message"].as_str().unwrap().contains("not allowed there"), "{error}");
    }
}

#[test]
fn a_name_that_is_no_one_live_mac_says_why_and_asks_no_machine() {
    for (selector, code) in
        [("twin", "selector.ambiguous"), ("laptop", "machine.offline"), ("sold", "machine.revoked")]
    {
        let (found, calls) = ask(selector, Ok(json!({"ok": true})));
        let Some(Err(error)) = found else { panic!("{selector}: {found:?}") };
        assert_eq!(error["code"], code, "{selector}");
        assert!(calls.iter().all(|call| !call.contains("probe")), "{selector}: {calls:?}");
    }
    let (found, _) = ask("twin", Ok(json!({"ok": true})));
    assert_eq!(found.unwrap().unwrap_err()["details"]["candidates"], json!(["k1", "k2"]));
}

/// The words for this machine, a Cloud VM's, an unknown name, and a computer with no acpmux.
#[test]
fn what_is_no_mac_of_the_hub_has_no_route() {
    for selector in ["current", "local", "machine_01", "vm:vm_a7b3c9", "vm_a7b3c9"] {
        let (found, calls) = ask(selector, Ok(json!({})));
        assert_eq!((found, calls.len()), (None, 0), "{selector}");
    }
    assert_eq!(ask("nowhere", Ok(json!({}))).0, None);
    let off = |_: &str, _: Value| Err(Refusal::new("acpmux.off", "no acpmux runs here"));
    let dir = tempfile::tempdir().unwrap();
    let known = KnownNames::at(dir.path());
    assert_eq!(decide("studio", off, || panic!("no account read"), &known), None);
}

#[test]
fn a_mac_with_no_route_here_is_refused_with_the_reason() {
    let mut off = routes();
    off["carrier"] = json!(false);
    off["carrierReason"] = json!("credential-unavailable");
    let mut bound = routes();
    bound["machines"][0] = json!({"host": "studio", "daemonId": "key-studio", "route": null,
        "refusal": {"reason": "route.bind", "error": "address in use"}});
    for (answer, reason) in [(off, "carrier.off"), (bound, "route.bind")] {
        let call = |method: &str, _: Value| {
            assert!(method.ends_with("routes"), "no probe without a route");
            Ok(answer.clone())
        };
        let dir = tempfile::tempdir().unwrap();
        let found = decide("studio", call, account, &KnownNames::at(dir.path()));
        assert_eq!(found.unwrap().unwrap_err()["details"]["reason"], reason);
    }
}

fn joined(id: &str, name: &str, key: Option<&str>, state: &str) -> Value {
    json!({"kind": "joined", "id": id, "name": name, "meshPeerId": key, "state": state})
}

/// The hub lists `machines` and every Mac admits; `rows` is the account.
fn reach(
    selector: &str,
    machines: &[Value],
    rows: &[Value],
    known: &KnownNames,
) -> Option<Result<(String, String), Value>> {
    let call = |method: &str, _: Value| {
        let routes = json!({"carrier": true, "machines": machines});
        Ok(if method.ends_with("probe") { json!({"ok": true}) } else { routes })
    };
    decide(selector, call, || Ok(rows.to_vec()), known)
}

/// Two of the account's Macs are named `laptop` and one sleeps, so the hub lists only the other:
/// that one took the command without a word.
#[test]
fn a_name_shared_with_a_mac_that_sleeps_is_refused_with_both_ids() {
    let dir = tempfile::tempdir().unwrap();
    let known = KnownNames::at(dir.path());
    let awake = [row("key-new", "laptop")];
    for (asleep, id) in [
        (joined("m_2", "laptop", Some("key-asleep"), "offline"), "key-asleep"),
        (joined("m_2", "Laptop", None, "offline"), "joined:m_2"),
    ] {
        let rows = [asleep, joined("m_9", "laptop", Some("key-new"), "online")];
        let error = reach("laptop", &awake, &rows, &known).unwrap().unwrap_err();
        assert_eq!(error["code"], "selector.ambiguous", "{error}");
        assert_eq!(error["details"]["candidates"], json!(["key-new", id]));
        assert!(error["message"].as_str().unwrap().contains(id), "{error}");
        // By its id it is one machine, and a removed one shares no name.
        assert!(reach("key-new", &awake, &rows, &known).unwrap().is_ok());
    }
    let rows = [joined("m_2", "laptop", Some("key-sold"), "revoked")];
    assert!(reach("laptop", &awake, &rows, &known).unwrap().is_ok());
}

/// A name that means another machine than when it was last used is refused with both ids, until
/// the person names that machine by its id.
#[test]
fn a_name_that_moved_to_another_machine_is_refused_until_its_id_is_used() {
    let dir = tempfile::tempdir().unwrap();
    let known = || KnownNames::at(dir.path());
    let (old, new) = ([row("key-old", "studio")], [row("key-new", "Studio")]);
    assert!(reach("studio", &old, &[], &known()).unwrap().is_ok());
    assert!(reach("STUDIO", &old, &[], &known()).unwrap().is_ok());
    for _ in 0..2 {
        let error = reach("studio", &new, &[], &known()).unwrap().unwrap_err();
        assert_eq!(error["code"], "machine.changed", "{error}");
        assert_eq!(error["details"]["knownId"], "key-old");
        assert_eq!(error["details"]["id"], "key-new");
    }
    // Another machine's id says nothing about this name.
    assert!(reach("key-b", &[row("key-b", "other")], &[], &known()).unwrap().is_ok());
    assert!(reach("studio", &new, &[], &known()).unwrap().is_err());
    assert!(reach("key-new", &new, &[], &known()).unwrap().is_ok());
    assert!(reach("studio", &new, &[], &known()).unwrap().is_ok());
    assert!(reach("studio", &old, &[], &known()).unwrap().is_err());
}

/// A refused command says nothing about who the name is.
#[test]
fn a_name_is_kept_only_after_the_machine_took_a_command() {
    let dir = tempfile::tempdir().unwrap();
    let known = KnownNames::at(dir.path());
    let call = |method: &str, _: Value| match method.ends_with("probe") {
        true => Err(Refusal::new("consent_declined", "no")),
        false => Ok(json!({"carrier": true, "machines": [row("key-a", "studio")]})),
    };
    assert!(decide("studio", call, || Ok(vec![]), &known).unwrap().is_err());
    assert!(!known.knows("studio"));
}

/// A Cloud VM titled as one of the person's Macs: the title alone is neither.
#[test]
fn a_mac_with_the_title_of_a_cloud_vm_is_found_beside_it() {
    let mut mac = row("key-a", "dev");
    mac["where"] = json!("device");
    let mut vm = row("key-vm", "dev");
    vm["where"] = json!("cloud");
    let answer = json!({"carrier": true, "machines": [mac, vm.clone()]});
    assert_eq!(macs_named("dev", &answer, &[]), ["key-a"]);
    let asleep = [joined("m_1", "dev", Some("key-b"), "offline")];
    assert_eq!(macs_named("dev", &json!({"machines": [vm]}), &asleep), ["key-b"]);
    assert!(macs_named("dev", &Value::Null, &[]).is_empty());
}
