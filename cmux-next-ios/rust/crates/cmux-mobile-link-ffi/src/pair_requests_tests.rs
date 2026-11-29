use super::*;

fn card(reply: &str) -> PairRequestCard {
    let mut cards = pair_requests_parse(reply.to_owned());
    assert_eq!(cards.len(), 1, "{reply}");
    cards.remove(0)
}

#[test]
fn only_a_mac_listing_the_capability_is_asked() {
    assert!(pair_requests_supported(vec!["needs-you-v1".into(), "pair-requests-v1".into()]));
    assert!(!pair_requests_supported(vec!["needs-you-v1".into()]));
    assert!(!pair_requests_supported(Vec::new()));
}

#[test]
fn a_listed_request_is_a_card_with_its_fingerprint_grouped() {
    let card = card(
        r#"{"requests":[{"deviceId":"probe","name":"Probe iPhone","kind":"phone","fingerprint":"1A2B3C4D5E6F7A8B","waitingMs":4200}]}"#,
    );
    assert_eq!(
        card,
        PairRequestCard {
            device_id: "probe".into(),
            name: "Probe iPhone".into(),
            kind: "phone".into(),
            fingerprint: "1a2b3c4d5e6f7a8b".into(),
            fingerprint_shown: "1a2b 3c4d 5e6f 7a8b".into(),
            waited_seconds: 4,
        }
    );
}

#[test]
fn rows_hostd_could_not_answer_are_dropped() {
    let reply = r#"{"requests":[
            {"name":"no id","fingerprint":"1a2b3c4d5e6f7a8b"},
            {"deviceId":"short","fingerprint":"1a2b"},
            {"deviceId":"nothex","fingerprint":"zzzzzzzzzzzzzzzz"},
            {"deviceId":"ok","fingerprint":"1a2b3c4d5e6f7a8b"}
        ]}"#;
    let cards = pair_requests_parse(reply.into());
    assert_eq!(cards.iter().map(|c| c.device_id.as_str()).collect::<Vec<_>>(), ["ok"]);
    assert_eq!(cards[0].name, "ok", "no name: the id");
    assert_eq!(cards[0].kind, "phone");
}

#[test]
fn unreadable_replies_give_no_cards() {
    for reply in ["", "nope", "{}", r#"{"requests":{}}"#, r#"{"error":"unpaired"}"#] {
        assert!(pair_requests_parse(reply.into()).is_empty(), "{reply}");
    }
}

#[test]
fn a_device_that_asked_again_shows_once_with_its_newest_keys() {
    let reply = r#"{"requests":[
            {"deviceId":"probe","fingerprint":"aaaaaaaaaaaaaaaa"},
            {"deviceId":"probe","fingerprint":"bbbbbbbbbbbbbbbb"}
        ]}"#;
    let cards = pair_requests_parse(reply.into());
    assert_eq!(cards.len(), 1);
    assert_eq!(cards[0].fingerprint, "bbbbbbbbbbbbbbbb");
}

#[test]
fn at_most_max_cards_show() {
    let rows = (0..20)
        .map(|i| format!(r#"{{"deviceId":"d{i}","fingerprint":"1a2b3c4d5e6f7a8b"}}"#))
        .collect::<Vec<_>>()
        .join(",");
    assert_eq!(pair_requests_parse(format!(r#"{{"requests":[{rows}]}}"#)).len(), MAX_CARDS);
}

#[test]
fn answer_args_name_the_device_and_fingerprint_with_allow_as_text() {
    let card = card(r#"{"requests":[{"deviceId":"probe","fingerprint":"1a2b3c4d5e6f7a8b"}]}"#);
    let args = pair_requests_answer_args(card.clone(), true);
    assert_eq!(args["action"], "answer");
    assert_eq!(args["deviceId"], "probe");
    assert_eq!(args["fingerprint"], "1a2b3c4d5e6f7a8b");
    assert_eq!(args["allow"], "true");
    assert_eq!(pair_requests_answer_args(card, false)["allow"], "false");
    assert_eq!(pair_requests_list_args()["action"], "list");
}

#[test]
fn polling_is_fast_while_a_card_shows_slow_while_recent_then_stops() {
    assert_eq!(pair_requests_poll_delay_ms(1, IDLE_WINDOW_MS * 10), Some(POLL_WHILE_SHOWN_MS));
    assert_eq!(pair_requests_poll_delay_ms(0, 0), Some(POLL_IDLE_MS));
    assert_eq!(pair_requests_poll_delay_ms(0, IDLE_WINDOW_MS - 1), Some(POLL_IDLE_MS));
    assert_eq!(pair_requests_poll_delay_ms(0, IDLE_WINDOW_MS), None);
}
