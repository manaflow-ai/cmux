use std::time::Duration;

use super::{echo_reply, machine_key};
use crate::hub_carrier::EchoRounds;

fn listed() -> Vec<(String, String)> {
    vec![
        ("k1".into(), "lane-a".into()),
        ("k2".into(), "lane-b".into()),
        ("k3".into(), "twin".into()),
        ("k4".into(), "twin".into()),
    ]
}

#[test]
fn a_hub_machine_is_found_by_host_or_by_its_id() {
    assert_eq!(machine_key(&listed(), "lane-b").unwrap(), "k2");
    assert_eq!(machine_key(&listed(), "k4").unwrap(), "k4");
}

#[test]
fn an_unlisted_or_shared_host_is_refused_by_name() {
    let unlisted = machine_key(&listed(), "nowhere").unwrap_err();
    assert!(unlisted.message.contains("no machine named nowhere"), "{}", unlisted.message);
    let shared = machine_key(&listed(), "twin").unwrap_err();
    assert!(shared.message.contains("2 machines are named twin"), "{}", shared.message);
}

#[test]
fn the_reply_has_each_round_trip_and_nearest_rank_percentiles() {
    let rounds = EchoRounds {
        open: Duration::from_micros(41_250),
        round_trips: (1..=100).map(Duration::from_millis).collect(),
        paths: vec!["relay".into()],
    };
    let v = echo_reply("lane-a", "k1", &rounds);
    assert_eq!(v["count"], 100);
    assert_eq!(v["openMs"], 41.25);
    assert_eq!(v["p50Ms"], 50.0);
    assert_eq!(v["p95Ms"], 95.0);
    assert_eq!(v["p99Ms"], 99.0);
    assert_eq!(v["minMs"], 1.0);
    assert_eq!(v["maxMs"], 100.0);
    assert_eq!(v["paths"][0], "relay");
    let one = echo_reply(
        "lane-a",
        "k1",
        &EchoRounds { round_trips: vec![Duration::from_millis(7)], ..rounds },
    );
    assert_eq!(one["p99Ms"], 7.0);
}
