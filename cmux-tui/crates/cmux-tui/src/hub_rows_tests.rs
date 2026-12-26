use serde_json::{Value, json};

use super::{NOT_ACCEPTED, offline_macs_note, one_row_each, saved_note};

/// Two Macs, as in the report that `cmux machine ls` listed none of the hub's and showed one of
/// them as offline: `studio` is up through the hub and saved as `old-studio` over a dead ssh.
pub(crate) fn studio(old_entry_hub_id: Value) -> Value {
    json!({
        "peers": [
            {"name": "old-studio", "url": "ssh://old-studio", "hubId": old_entry_hub_id,
             "connected": false, "state": "offline", "carrier": null,
             "health": {"device": "mac-studio"}},
            {"name": "studio", "via": "hub", "where": "device", "connected": true,
             "state": "connected"},
        ],
        "hubMachines": [{"daemonId": "key-studio", "host": "studio", "where": "device"}],
    })
}

fn names(rows: &[Value]) -> Vec<&str> {
    rows.iter().filter_map(|row| row["name"].as_str()).collect()
}

#[test]
fn a_saved_peer_that_proved_to_be_a_hub_machine_is_that_row() {
    let rows = one_row_each(&studio(json!("key-studio")));
    assert_eq!(names(&rows), ["studio"]);
    assert_eq!(rows[0]["daemonId"], "key-studio");
    assert_eq!(rows[0]["savedAs"], json!(["old-studio"]));
    assert_eq!((&rows[0]["connected"], &rows[0]["state"]), (&json!(true), &json!("connected")));
    assert_eq!(rows[0]["device"], "mac-studio", "what the ssh link learned of it is kept");
}

#[test]
fn a_saved_peer_with_no_proof_or_another_id_stays_its_own_row() {
    for id in [Value::Null, json!("key-other")] {
        let rows = one_row_each(&studio(id.clone()));
        assert_eq!(names(&rows), ["old-studio", "studio"], "{id}");
        assert_eq!(rows[0]["connected"], false, "{id}");
        assert!(rows[1].get("savedAs").is_none(), "{id}");
    }
}

/// acpmux leaves a hub machine out of `peers` when a saved peer has its name. A name is no
/// proof, so the live machine is a row, and the saved one stays beside it until it proves itself.
#[test]
fn a_hub_machine_behind_a_saved_peer_of_its_name_is_still_listed() {
    let mut answer = studio(Value::Null);
    answer["peers"] = json!([{"name": "studio", "url": "ssh://studio", "connected": false}]);
    let rows = one_row_each(&answer);
    assert_eq!(names(&rows), ["studio", "studio"]);
    let hub = rows.iter().find(|row| row["via"] == "hub").expect("the live machine is a row");
    assert_eq!((&hub["connected"], &hub["daemonId"]), (&json!(true), &json!("key-studio")));

    answer["peers"][0]["hubId"] = json!("key-studio");
    let rows = one_row_each(&answer);
    assert_eq!((rows.len(), &rows[0]["connected"]), (1, &json!(true)));
    assert_eq!(rows[0]["savedAs"], json!(["studio"]));
}

/// Two machines that heartbeat with one host name are two machines.
#[test]
fn two_hub_machines_of_one_name_are_two_rows() {
    let answer = json!({
        "peers": [{"name": "twin", "via": "hub", "where": "device", "connected": true}],
        "hubMachines": [{"daemonId": "k1", "host": "twin", "where": "device"},
                        {"daemonId": "k2", "host": "twin", "where": "device"}],
    });
    let rows = one_row_each(&answer);
    let ids: Vec<&str> = rows.iter().filter_map(|row| row["daemonId"].as_str()).collect();
    assert_eq!(ids, ["k1", "k2"]);
}

/// An acpmux from before `hubMachines` proves nothing: its rows are the list as they are.
#[test]
fn an_older_acpmux_lists_its_rows_unchanged() {
    let mut answer = studio(Value::Null);
    answer.as_object_mut().unwrap().remove("hubMachines");
    assert_eq!(one_row_each(&answer), answer["peers"].as_array().unwrap().clone());
    assert!(one_row_each(&Value::Null).is_empty());
}

/// A shell with no sign-in, or an expired one, listed no offline Mac and did not say so. One line
/// says why and names the variable that is read; another failure keeps its own words.
#[test]
fn a_list_with_no_account_says_why_and_what_to_run() {
    let note = offline_macs_note(None, |_| None).unwrap();
    assert!(note.contains("no cmux sign-in") && note.contains("cmux auth token"), "{note}");
    let expired = format!("{NOT_ACCEPTED} (401 token.expired)");
    let with = |set: &'static str| {
        offline_macs_note(Some(&expired), |key| (key == set).then(|| "old".to_owned())).unwrap()
    };
    assert!(with("CMUX_TOKEN").contains(r#"export CMUX_TOKEN="$(cmux auth token)""#));
    assert!(with("CMUX_CLOUD_ACCESS_TOKEN").contains("export CMUX_CLOUD_ACCESS_TOKEN="));
    assert!(with("neither").contains("pass a new token"), "a flag gave it");
    for note in [note, with("CMUX_TOKEN")] {
        assert!(note.starts_with("offline Macs of your account") && !note.contains('\n'));
    }
    assert_eq!(offline_macs_note(Some("the cmux platform did not answer"), |_| None), None);
}

#[test]
fn a_saved_ssh_entry_that_is_down_names_the_command_that_removes_it() {
    let peer = |name: &str, url: &str, up: bool| json!({"name": name, "url": url, "connected": up});
    assert_eq!(
        saved_note(&peer("old-studio", "ssh://me@studio", false)).as_deref(),
        Some("saved SSH entry; to remove it: cmux device remove peer:old-studio")
    );
    let odd = saved_note(&peer("old studio", "ssh://studio", false)).unwrap();
    assert!(odd.ends_with("cmux device remove 'peer:old studio'"), "{odd}");
    assert_eq!(saved_note(&peer("up", "ssh://up", true)), None);
    assert_eq!(saved_note(&peer("socket", "ws://127.0.0.1:9", false)), None);
    assert_eq!(saved_note(&json!({"name": "studio", "via": "hub", "url": "ssh://x"})), None);
    let parked = json!({"name": "vm", "url": "ws://vm:9", "connected": false, "parked": true});
    let line = "saved entry; to remove it: cmux device remove peer:vm";
    assert_eq!(saved_note(&parked).as_deref(), Some(line));
}

/// A machine's heartbeat names its host: `mac\x1b[2J` cleared the screen of the person who read
/// `cmux machine list`, and a bidirectional mark showed one name as another.
#[test]
fn a_hostile_host_name_reaches_no_row_raw() {
    let hostile = "mac\u{1b}[2J\u{1b}]0;x\u{7}\u{202E}";
    let rows = super::one_row_each(&serde_json::json!({
        "peers": [{"name": hostile, "url": "ssh://b", "hubId": "k", "error": hostile},
                  {"name": hostile, "url": "ssh://c", "error": hostile}],
        "hubMachines": [{"daemonId": "k", "host": hostile, "where": "device"}]}));
    assert_eq!(rows.len(), 2, "{rows:?}");
    let shown = serde_json::Value::Array(rows).to_string();
    // JSON writes a control character as an escape.
    assert!(!shown.contains("\\u") && !shown.contains('\u{202E}'), "{shown}");
    assert!(shown.contains("mac[2J]0;x"), "{shown}");
}
