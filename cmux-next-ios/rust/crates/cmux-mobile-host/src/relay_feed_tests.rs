use super::*;

#[test]
fn only_on_turns_it_on() {
    assert!(!enabled_in(|_| None));
    assert!(!enabled_in(|_| Some("1".into())));
    assert!(!enabled_in(|_| Some("off".into())));
    assert!(enabled_in(|name| (name == ENV).then(|| " ON ".into())));
}

#[test]
fn surface_names_stay_in_the_relays_bound() {
    assert!(valid_surface("chat/00000000-0000-7000-8000-000000000001"));
    assert!(valid_surface(WORKSPACES));
    assert!(!valid_surface("chat/has space"));
    assert!(!valid_surface(&chat_surface(&"x".repeat(90))));
}

#[test]
fn a_first_screen_keeps_a_chats_newest_events() {
    let events: Vec<Value> = (1..=100)
        .map(|seq| json!({"seq": seq, "kind": "transcript", "msg": {"text": "y".repeat(400)}}))
        .collect();
    let page = json!({"sessionId": "s", "events": events, "hasMore": false, "lastSeq": 100});
    let screen: Value = serde_json::from_slice(&first_screen("chat/s", &page).unwrap()).unwrap();
    assert!(serde_json::to_vec(&screen).unwrap().len() <= FIRST_SCREEN_BYTES);
    let kept = screen["events"].as_array().unwrap();
    assert_eq!(kept.last().unwrap()["seq"], 100);
    assert_eq!(screen["olderBefore"], kept[0]["seq"]);
    assert_eq!(screen["hasMore"], true);
    assert_eq!(screen["sessionId"], "s");
    let small = json!({"sessionId": "s", "events": []});
    assert_eq!(first_screen("chat/s", &small).unwrap(), serde_json::to_vec(&small).unwrap());
    assert!(first_screen(WORKSPACES, &json!({"w": "z".repeat(FIRST_SCREEN_BYTES)})).is_none());
}
