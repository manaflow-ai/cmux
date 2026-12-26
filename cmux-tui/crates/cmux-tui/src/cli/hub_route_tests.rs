use std::cell::RefCell;

use serde_json::{Value, json};

use super::decide;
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
    let found = decide(selector, call, account);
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

/// Everything else stays as it was: the local daemon's words, a Cloud VM's, an unknown name, and
/// a computer with no acpmux.
#[test]
fn what_is_no_mac_of_the_hub_is_left_to_the_local_daemon() {
    for selector in ["current", "local", "machine_01", "vm:vm_a7b3c9", "vm_a7b3c9"] {
        let (found, calls) = ask(selector, Ok(json!({})));
        assert_eq!((found, calls.len()), (None, 0), "{selector}");
    }
    assert_eq!(ask("nowhere", Ok(json!({}))).0, None);
    let off = |_: &str, _: Value| Err(Refusal::new("acpmux.off", "no acpmux runs here"));
    assert_eq!(decide("studio", off, || panic!("no account read")), None);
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
        let found = decide("studio", call, account);
        assert_eq!(found.unwrap().unwrap_err()["details"]["reason"], reason);
    }
}
