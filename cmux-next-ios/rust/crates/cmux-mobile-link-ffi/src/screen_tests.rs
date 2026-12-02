use serde_json::{Value, json};

use super::*;

#[test]
fn answers_as_the_mac_and_names_its_errors() {
    let request = json!({"longEdge": 1179, "displayLongEdge": 3456, "now": 0.0});
    let phone: Value =
        serde_json::from_str(&screen_json("screen_demand_report".into(), request.to_string()).unwrap())
            .unwrap();
    let mac = json::respond("screen_demand_report", request.to_string().as_bytes()).unwrap();
    assert_eq!(phone, mac);
    assert_eq!(
        screen_json("screen_nope".into(), "{}".into()),
        Err(ScreenJsonError::UnknownOperation { operation: "screen_nope".into() })
    );
    assert!(matches!(
        screen_json("screen_demand_report".into(), "[".into()),
        Err(ScreenJsonError::Invalid { .. })
    ));
}
