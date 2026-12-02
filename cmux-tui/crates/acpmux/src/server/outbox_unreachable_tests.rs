//! RFD 0220 B8: a delivery whose machine is unreachable goes to its target's starter or lead,
//! once, under a `forwarded:` line; one that may have reached anyone never changes target.

use super::retry_delay_tests::delivery;
use super::*;
use crate::config::{Config, StoreMode};

fn hub() -> Arc<Hub> {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    Hub::new(config, store)
}

fn post() -> crate::mesh::OutMessage {
    crate::mesh::OutMessage {
        to: Default::default(),
        from: Default::default(),
        kind: crate::mesh::Kind::Prompt,
        op: None,
        body: String::new(),
        mode: crate::mesh::Mode::Now,
        idempotency_key: "k".into(),
    }
}

fn with_prompt(mut d: Delivery) -> Delivery {
    d.request["prompt"] = json!([{"type": "text", "text": "keep going"}]);
    d
}

#[test]
fn a_delivery_that_reached_no_one_is_forwarded_once_with_a_header() {
    let hub = hub();
    hub.outbox.add(with_prompt(delivery(1, false))).unwrap();
    assert!(forward_to_successor(&hub, "d", "gone", "near/coord", 0));
    let d = hub.outbox.get("d").unwrap();
    assert_eq!(d.target, "near/coord");
    assert_eq!(d.request["sessionId"], "near/coord");
    let first = d.request["prompt"][0]["text"].as_str().unwrap();
    assert!(first.starts_with("forwarded: gone unreachable"), "{first}");
    assert!(first.contains("gone/lane"), "names who it was for: {first}");
    assert_eq!(d.request["prompt"][1]["text"], "keep going", "the message itself is kept");
    assert_eq!(d.request["_meta"]["acpmux"]["promptId"], "p", "same prompt id: runs once");
    assert_eq!(d.request["_meta"]["acpmux"]["forwardedFrom"], "gone/lane");
    assert!(d.never_sent && d.pin.is_none() && d.relay_post.is_none());
    assert!(!forward_to_successor(&hub, "d", "gone", "x/y", MAX_MOVES_FOLLOWED), "bounded");
}

#[test]
fn one_the_hub_or_a_direct_copy_may_hold_is_never_forwarded() {
    let hub = hub();
    let mut held = with_prompt(delivery(1, false));
    held.relay_post = Some(post());
    assert!(!held.reached_no_one());
    hub.outbox.add(held).unwrap();
    forward_to_successor(&hub, "d", "gone", "near/coord", 0);
    assert_eq!(hub.outbox.get("d").unwrap().target, "gone/lane", "the hub may hold it");

    let mut unreached = with_prompt(delivery(1, false));
    unreached.relay_post = Some(post());
    unreached.relay_unreached = true;
    assert!(unreached.reached_no_one(), "every post failed before it left");
    let mut direct = with_prompt(delivery(1, false));
    direct.direct_maybe = true;
    assert!(!direct.reached_no_one());
    let mut taken = with_prompt(delivery(1, false));
    taken.never_sent = false;
    assert!(!taken.reached_no_one());
}
