use serde_json::json;

use super::*;

fn w(s: &str) -> Vec<String> {
    s.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn parses_a_session_or_the_chat_it_runs_in() {
    assert_eq!(parse_in(&w("s-1"), None).unwrap(), Parsed::Run { session: "s-1".into() });
    assert_eq!(parse_in(&w(""), Some("me".into())).unwrap(), Parsed::Run { session: "me".into() });
    assert_eq!(parse_in(&w("@"), Some("me".into())).unwrap(), Parsed::Run { session: "me".into() });
    assert_eq!(parse_in(&w("--help"), None).unwrap(), Parsed::Help);
    assert!(parse_in(&w(""), None).is_err(), "outside a chat SESSION is required");
    assert!(parse_in(&w("s-1 s-2"), None).is_err());
    assert!(parse_in(&w("s-1 --on cloud"), None).is_err());
}

#[test]
fn a_chat_a_cloud_machine_holds_names_it() {
    let row = json!({"auto": true, "mode": "auto", "state": "cloud", "here": false,
                     "keepInCloud": false, "machine": "vm_7"});
    assert_eq!(machine_of("s-1", &row).unwrap(), "vm_7");
    let answer = json!({"autoSession": row});
    assert_eq!(row_in(&answer), Some(&row));
    assert_eq!(row_in(&json!({"result": {"autoSession": row}})), Some(&row));
}

#[test]
fn a_chat_on_this_mac_answers_not_on_machine() {
    let local = json!({"auto": false, "mode": "local", "state": "local", "here": true,
                       "keepInCloud": false});
    let answer = machine_of("s-1", &local).unwrap_err();
    assert_eq!(answer["status"], "not_on_machine");
    assert_eq!(answer["mode"], "local");
    assert_eq!(answer["session_id"], "s-1");

    let auto_here = json!({"auto": true, "mode": "auto", "state": "local", "here": true,
                           "keepInCloud": false});
    let answer = machine_of("s-1", &auto_here).unwrap_err();
    assert_eq!(
        (answer["status"].as_str(), answer["mode"].as_str()),
        (Some("not_on_machine"), Some("auto"))
    );
    assert!(answer["why"].as_str().unwrap().contains("this Mac"));

    // On its way, no machine named yet.
    let resuming = json!({"auto": true, "mode": "cloud", "state": "resuming", "here": false,
                          "keepInCloud": true});
    assert_eq!(machine_of("s-1", &resuming).unwrap_err()["state"], "resuming");
}
