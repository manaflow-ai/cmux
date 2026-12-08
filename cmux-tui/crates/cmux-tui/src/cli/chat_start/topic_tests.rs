//! `topic.rs`: `--topic T` claims `topic:T` on every route.

use super::*;

#[test]
fn a_topic_is_its_role_address_or_refused() {
    assert_eq!(address("lane-x").unwrap(), "topic:lane-x");
    assert_eq!(address(" topic:lane-x ").unwrap(), "topic:lane-x");
    for bad in ["", "has space", "a/b", &"x".repeat(129)] {
        assert!(address(bad).is_err(), "{bad:?}");
    }
}

#[test]
fn the_role_goes_before_the_prompt() {
    let mut words: Vec<String> = ["--harness", "claude", "--", "go"].map(str::to_owned).to_vec();
    role_words(&mut words, Some("topic:lane-x"));
    assert_eq!(words, ["--harness", "claude", "--role=topic:lane-x", "--", "go"]);
    let mut none = vec!["--harness".to_owned()];
    role_words(&mut none, None);
    assert_eq!(none, ["--harness"]);
}

#[test]
fn a_cloud_chat_claims_its_topic_on_the_machine_and_says_so() {
    let mut ran = String::new();
    let mut answer = json!({});
    claim_on_machine(
        |script| {
            ran = script.to_owned();
            Ok("{}".to_owned())
        },
        "P; ",
        "topic:lane-x",
        "sess-1",
        &mut answer,
    );
    assert_eq!(ran, "P; \"$c\" acp role claim topic:lane-x --session sess-1 --json");
    assert_eq!(answer["address"], "topic:lane-x");
    let mut answer = json!({});
    claim_on_machine(|_| Err(json!("no")), "", "topic:x", "s", &mut answer);
    assert!(answer.get("address").is_none());
    assert_eq!(answer["address_error"]["address"], "topic:x");
}

#[test]
fn a_start_with_a_topic_claims_it_here_on_a_peer_and_in_cloud() {
    use super::super::{Machine, Parsed, cloud_words, here_words, parse_with, peer_words};
    let words: Vec<String> = ["--topic", "lane-x", "go"].map(str::to_owned).to_vec();
    let Parsed::Run(start) = parse_with(&words, None, || None).unwrap() else { panic!("help") };
    assert_eq!(start.topic.as_deref(), Some("topic:lane-x"));
    let here = here_words(&[], &start).unwrap();
    assert!(here.contains(&"--role=topic:lane-x".to_owned()), "{here:?}");
    let peer = peer_words(&[], &start, "studio").unwrap();
    assert!(peer.contains(&"--role=topic:lane-x".to_owned()), "{peer:?}");
    let cloud = cloud_words(&start, &Machine::New).unwrap();
    let at = cloud.iter().position(|w| w == "--topic").expect("cloud --topic");
    assert_eq!(cloud[at + 1], "topic:lane-x");
    let bad: Vec<String> = ["--topic", "a b", "go"].map(str::to_owned).to_vec();
    assert!(parse_with(&bad, None, || None).is_err());
}
