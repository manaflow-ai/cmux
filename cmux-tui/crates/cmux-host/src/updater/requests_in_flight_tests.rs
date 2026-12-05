use super::*;
use serde_json::json;

/// A request acpmux is serving holds the update as a turn does (a Cloud machine's update cut an
/// agent's start and commands run on the machine, 2026-12-01); an acpmux too old to say holds
/// nothing more.
#[test]
fn requests_in_flight_hold_the_update() {
    let status = json!({"pid": 7, "requestsInFlight": ["session/new", "_acpmux/sessions"]});
    assert_eq!(
        requests_in_flight_in(&status.to_string()),
        vec!["acpmux request session/new".to_owned(), "acpmux request _acpmux/sessions".to_owned()]
    );
    assert!(
        requests_in_flight_in(&json!({"pid": 7, "requestsInFlight": []}).to_string()).is_empty()
    );
    assert!(requests_in_flight_in(&json!({"pid": 7}).to_string()).is_empty());
    assert!(requests_in_flight_in("not json").is_empty());
}
