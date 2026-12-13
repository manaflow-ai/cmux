use super::*;
use std::collections::BTreeMap;

const GATEWAY: (&str, &str) = ("ANTHROPIC_BASE_URL", "http://127.0.0.1:4016");

fn run(pairs: &[(&str, &str)]) -> Option<String> {
    let mut env: BTreeMap<String, String> =
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect();
    env.entry(GATEWAY.0.to_owned()).or_insert_with(|| GATEWAY.1.to_owned());
    custom_headers(|k| env.get(k).cloned(), false)
}

#[test]
fn a_direct_anthropic_chat_sends_no_priority() {
    let env = |pairs: &[(&str, &str)]| -> BTreeMap<String, String> {
        pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
    };
    // A plain `claude` on the person's own login: no base URL.
    let plain = env(&[(ENV, INTERACTIVE)]);
    assert_eq!(custom_headers(|k| plain.get(k).cloned(), false), None);
    // Anthropic's own API named by hand is not a gateway either.
    let direct = env(&[(ENV, BACKGROUND), ("ANTHROPIC_BASE_URL", "https://api.anthropic.com")]);
    assert_eq!(custom_headers(|k| direct.get(k).cloned(), false), None);
    // A gateway launcher with no base URL still reaches its gateway.
    assert_eq!(
        custom_headers(|k| plain.get(k).cloned(), true).as_deref(),
        Some("X-Subrouter-Priority: interactive")
    );
    // A gateway base URL gets it.
    let gw =
        env(&[(ENV, "coordinator"), ("ANTHROPIC_BASE_URL", "http://model-gateway.example:4016/")]);
    assert_eq!(
        custom_headers(|k| gw.get(k).cloned(), false).as_deref(),
        Some("X-Subrouter-Priority: coordinator")
    );
    // Never a background one, even to a gateway.
    let bg = env(&[(ENV, BACKGROUND), ("ANTHROPIC_BASE_URL", "http://model-gateway.example:4016/")]);
    assert_eq!(custom_headers(|k| bg.get(k).cloned(), false), None);
}

#[test]
fn person_chats_and_coordinators_are_interactive() {
    assert_eq!(classify("claude-17", true), INTERACTIVE);
    for coord in ["claude-gw-coord", "claude-gw-coord-old", "interim-coord", "web-coord"] {
        assert_eq!(classify(coord, false), INTERACTIVE, "{coord}");
    }
    for lane in ["ci-217x-dictator", "merge-dictator-2", "ask-efe8c0bf62", "ASK-gui-chats"] {
        assert_eq!(classify(lane, false), INTERACTIVE, "{lane}");
    }
    for lane in
        ["lane-gateway", "helper-3", "optchat-a-sub", "coordinator-relay", "coord", "task-ask-x"]
    {
        assert_eq!(classify(lane, false), BACKGROUND, "{lane}");
    }
}

#[test]
fn leaders_interim_coordinators_and_chief_are_interactive_by_role() {
    // The live coordinators of 2026-11-24, which the names alone left background.
    for (name, leads) in [
        ("interim-coord-2", 0),
        ("coord-successor", 3),
        ("coord-deputy-r2", 1),
        ("coord-dispatcher", 2),
        ("chief", 0),
    ] {
        assert_eq!(classify_role(name, false, leads, None), INTERACTIVE, "{name}");
    }
    // A coordinator's own lanes stay background: they lead nobody.
    for name in ["coord-successor/ws-disk", "coord-overload-inbox", "helper-3", "chief/sub"] {
        assert_eq!(classify_role(name, false, 0, None), BACKGROUND, "{name}");
    }
    // The names classify() knew still count, under a parent's prefix too.
    assert_eq!(classify_role("x/claude-gw-coord", false, 0, None), INTERACTIVE);
    assert_eq!(classify_role("lane-3", true, 0, None), INTERACTIVE);
}

#[test]
fn the_priority_tag_wins_over_the_role() {
    assert_eq!(classify_role("helper-3", false, 0, Some("Interactive")), INTERACTIVE);
    assert_eq!(classify_role("coord-successor", false, 4, Some("background")), BACKGROUND);
    assert_eq!(classify_role("helper-3", false, 0, Some("urgent")), BACKGROUND);
}

#[test]
fn appends_after_existing_lines_and_replaces_an_older_priority() {
    let got = run(&[
        (ENV, "interactive"),
        (HEADERS_ENV, "X-Subrouter-Session: s1\nx-subrouter-priority: background"),
    ]);
    assert_eq!(got.as_deref(), Some("X-Subrouter-Session: s1\nX-Subrouter-Priority: interactive"));
    assert_eq!(run(&[(ENV, "batch")]).as_deref(), Some("X-Subrouter-Priority: batch"));
}

/// Lawrence, 2026-12-04: every request goes to the gateway at interactive priority, never
/// background. acpmux neither sets the background class in an agent's env (its children
/// inherit it) nor sends it as a header, whoever asked: the hub, a profile, a login's line.
fn bare_profile() -> crate::config::HarnessProfile {
    serde_json::from_value(serde_json::json!({"argv": ["/usr/bin/true"]})).unwrap()
}

#[test]
fn background_is_never_set_nor_sent() {
    for value in [BACKGROUND, "Background", " lane "] {
        assert!(is_background(value), "{value}");
        // The hub's class for a session no person made.
        let profile = bare_profile();
        let spawned = profile_with(&profile, BACKGROUND);
        assert_eq!(spawned.env.get(ENV), None, "the hub's background class is not exported");
        // A profile's own background value goes too.
        let mut own = bare_profile();
        own.env.insert(ENV.to_owned(), value.to_owned());
        assert_eq!(profile_with(&own, BACKGROUND).env.get(ENV), None, "{value}");
        assert_eq!(
            profile_with(&own, INTERACTIVE).env.get(ENV).map(String::as_str),
            Some(INTERACTIVE),
            "{value}"
        );
        // A background header line a login had is dropped; nothing replaces it.
        let line = format!("X-Subrouter-Session: s1\nX-Subrouter-Priority: {value}");
        assert_eq!(
            run(&[(ENV, value), (HEADERS_ENV, &line)]).as_deref(),
            Some("X-Subrouter-Session: s1"),
            "{value}"
        );
    }
    for value in [INTERACTIVE, "coordinator", "batch", "person"] {
        assert!(!is_background(value), "{value}");
    }
    let mut env = BTreeMap::new();
    set(&mut env, "helper-3", false);
    assert_eq!(env.get(ENV), None, "a lane's class is no env value");
}

#[test]
fn unset_or_unknown_changes_nothing() {
    assert_eq!(run(&[(HEADERS_ENV, "A: b")]), None);
    assert_eq!(run(&[(ENV, "urgent\nX-Evil: 1")]), None);
}

#[test]
fn a_profile_value_wins() {
    let mut env = BTreeMap::new();
    set(&mut env, "lane-1", true);
    assert_eq!(env.get(ENV).map(String::as_str), Some(INTERACTIVE));
    let mut env = BTreeMap::from([(ENV.to_owned(), "batch".to_owned())]);
    set(&mut env, "x-coord", true);
    assert_eq!(env.get(ENV).map(String::as_str), Some("batch"));
}

/// A create's `_meta.acpmux.tags.priority` (`asked_tag`): only the two classes the tag names.
#[test]
fn a_create_asks_for_its_class_in_its_tags() {
    let meta =
        |v: serde_json::Value| asked_tag(Some(&serde_json::json!({"tags": {"priority": v}})));
    assert_eq!(meta(serde_json::json!("interactive")).as_deref(), Some(INTERACTIVE));
    assert_eq!(meta(serde_json::json!(" Background ")).as_deref(), Some(BACKGROUND));
    assert_eq!(meta(serde_json::json!("batch")), None);
    assert_eq!(meta(serde_json::json!(true)), None);
    assert_eq!(asked_tag(Some(&serde_json::json!({"tags": {}}))), None);
    assert_eq!(asked_tag(None), None);
}
