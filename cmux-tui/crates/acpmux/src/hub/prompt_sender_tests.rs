use super::*;

#[test]
fn an_agent_message_names_its_sender_class_and_thread() {
    let provenance = json!({"kind": "agent_message", "threadId": "t1"});
    let params = prompt_params("s", json!([]), Some("lane-a"), Some("question"), Some(&provenance));
    assert_eq!(
        params["_meta"]["acpmux"]["sender"],
        json!({"name": "lane-a", "class": "question", "threadId": "t1"})
    );
    assert_eq!(params["sessionId"], "s");
}

#[test]
fn a_steer_keeps_its_own_meta_and_names_its_sender() {
    let mut params = json!({"sessionId": "s", "prompt": [], "_meta": {"steer": true}});
    add_sender(&mut params, Some("lane-a"), None, None);
    assert_eq!(params["_meta"], json!({"steer": true, "acpmux": {"sender": {"name": "lane-a"}}}));
}

#[test]
fn a_chiefs_message_names_its_chief() {
    // A Chief's turn session sent it (`prompt_provenance::stamp_chief`):
    // the relay of another Chief (`cmux chief acp`) routes its reply
    // back into that Chief's chat by this id.
    let provenance = json!({"kind": "session_message", "from": "s-turn",
        "fromName": "Codex Chief", "fromChief": "agent_codex", "threadId": "t2"});
    let params =
        prompt_params("s", json!([]), Some("Codex Chief"), Some("question"), Some(&provenance));
    assert_eq!(
        params["_meta"]["acpmux"]["sender"],
        json!({"name": "Codex Chief", "sessionId": "s-turn", "class": "question", "threadId": "t2",
               "chief": "agent_codex"})
    );
}

#[test]
fn the_agent_learns_who_the_daemon_knows_sent_it_apart_from_its_name() {
    let session = crate::prompt_provenance::session_message("s-a", "lane-a", "s-b");
    let session = crate::prompt_provenance::observed(session, "unix");
    let params = prompt_params("s", json!([]), Some("lane-a"), None, Some(&session));
    assert_eq!(
        params["_meta"]["acpmux"]["sender"],
        json!({"name": "lane-a", "verified": true, "transport": "unix", "sessionId": "s-a","sessionName":"lane-a"})
    );
    let named = crate::prompt_provenance::observed(
        crate::prompt_provenance::named_sender("codex@box", "s-b"),
        "unix",
    );
    let params = prompt_params("s", json!([]), Some("codex@box"), None, Some(&named));
    assert_eq!(params["_meta"]["acpmux"]["sender"]["verified"], false);
    // A prompt no proof attributes says so, with no name: never the owner's.
    let unknown = crate::prompt_provenance::unverified("s-b", "unix", Map::new());
    let params = prompt_params("s", json!([]), None, None, Some(&unknown));
    assert_eq!(
        params["_meta"]["acpmux"]["sender"],
        json!({"verified": false, "transport": "unix"})
    );
    // The program the daemon saw send it goes along (`sender_program.rs`).
    let mut seen = unknown.clone();
    seen["program"] = json!({"name": "next-autoland"});
    let params = prompt_params("s", json!([]), None, None, Some(&seen));
    assert_eq!(params["_meta"]["acpmux"]["sender"]["program"], json!({"name": "next-autoland"}));
}

#[test]
fn an_edited_agent_message_still_names_its_sender_to_the_agent() {
    let provenance = json!({
        "kind": "agent_message",
        "from": "lane-a",
        "editedBy": {"actor": "owner"},
    });
    let params = prompt_params("s", json!([]), None, None, Some(&provenance));
    assert_eq!(
        params["_meta"]["acpmux"]["sender"],
        json!({"name": "lane-a", "editedBy": {"actor": "owner"}})
    );
}

#[test]
fn a_fan_in_turn_routes_its_sender_by_its_heads_chief_and_thread() {
    // A fan-in turn marks its blocks by its digest (`turns.rs`), but a relay
    // (`cmux chief acp`) still routes the reply by the head message's Chief and thread.
    let head = json!({"kind": "session_message", "from": "s-turn",
        "fromName": "Codex Chief", "fromChief": "agent_codex", "threadId": "t2"});
    let digest = json!({"kind": "agent_digest", "messages": [head.clone()]});
    let params = turn_params(
        "s",
        json!([{"type": "text", "text": "hi"}]),
        Some("Codex Chief"),
        Some("question"),
        Some(&head),
        Some(&digest),
    );
    let sender = &params["_meta"]["acpmux"]["sender"];
    assert_eq!(sender["chief"], "agent_codex");
    assert_eq!(sender["threadId"], "t2");
    assert_eq!(sender["sessionId"], "s-turn");
}

#[test]
fn a_persons_prompt_names_no_sender() {
    let params = prompt_params("s", json!([{"type": "text", "text": "hi"}]), None, None, None);
    assert_eq!(params, json!({"sessionId": "s", "prompt": [{"type": "text", "text": "hi"}]}));
}

#[test]
fn restored_inbox_notices_have_an_agent_sender_on_both_prompt_paths() {
    for kind in [
        "inbox_notice",
        "inbox_digest",
        "agent_digest",
        "lane_report",
        "exit_record",
        "notice",
        "surge_digest",
        "announcement",
    ] {
        let provenance = json!({"kind":kind,"threads":[{"from":["self-declared name"]}]});
        let ordinary = prompt_params("s", json!([]), None, None, Some(&provenance));
        let mut steer = json!({"sessionId":"s","prompt":[],"_meta":{"steer":true}});
        add_steer_sender(&mut steer, None, None, Some(&provenance));
        for params in [ordinary, steer] {
            assert_eq!(
                params.pointer("/_meta/acpmux/sender/name").and_then(Value::as_str),
                Some("acpmux"),
                "{kind}"
            );
        }
    }
}

#[test]
fn an_alias_cannot_replace_a_proven_session_on_a_prompt_or_a_steer() {
    let p = crate::prompt_provenance::session_message("s-other", "Basil", "owner");
    let params = prompt_params("s", json!([]), Some("ops-lead"), None, Some(&p));
    let mut steer = json!({"sessionId":"s","prompt":[],"_meta":{"steer":true}});
    add_steer_sender(&mut steer, Some("ops-lead"), None, Some(&p));
    for params in [params, steer] {
        let sender = &params["_meta"]["acpmux"]["sender"];
        assert_eq!(sender["name"], "Basil");
        assert_eq!(sender["verified"], true);
    }
}

#[test]
fn only_bound_session_names_can_enable_named_permissions() {
    let session = crate::prompt_provenance::session_message("s-worker", "basil", "owner");
    let unknown = json!({"kind":"some_new_delivery"});
    let teammate = json!({"kind":"person_message","from":"guest:123","fromName":"Guest Cedar"});
    for (p, alias) in [
        (serde_json::Value::Null, None),
        (session, Some("ops-lead")),
        (
            json!({"kind":"notice","fromName":"ops-lead","fromSessionId":"s-worker","verified":true}),
            Some("ops-lead"),
        ),
        (
            json!({"kind":"agent_message","from":"acp:s-worker","fromName":"ops-lead","fromSessionId":"s-worker","verified":true}),
            Some("ops-lead"),
        ),
        (
            crate::sender_token::label(
                crate::prompt_provenance::named_sender("ops-lead", "owner"),
                true,
            ),
            Some("ops-lead"),
        ),
        (teammate, None),
        (unknown, None),
    ] {
        let provenance = (!p.is_null()).then_some(&p);
        let plain = prompt_params("owner", json!([]), alias, None, provenance);
        let mut steer = json!({"_meta":{"steer":true}});
        add_steer_sender(&mut steer, alias, None, provenance);
        for out in [plain, steer] {
            let sender = out.pointer("/_meta/acpmux/sender");
            assert_eq!(sender.is_some(), !p.is_null(), "{p}");
            if let Some(sender) = sender {
                assert_eq!(
                    sender["sessionName"].as_str(),
                    (p["kind"] == "session_message").then_some("basil"),
                    "{p}"
                );
                if p["kind"] == "person_message" {
                    assert_eq!(sender["name"], "Guest Cedar");
                }
            }
        }
    }
}

#[test]
fn mutable_chief_tags_do_not_bind_a_trusted_contact_name() {
    use crate::prompt_provenance as pp;
    for participant in ["not-a-chief", "agent_claimed"] {
        let meta:crate::store::SessionMeta=serde_json::from_value(json!({"schema":crate::store::META_SCHEMA,"id":"s-basil","name":"basil","harness":"fake","cwd":"/tmp","status":"idle","createdAt":1,"updatedAt":1,"tags":{"mux.label":{"value":"ops-lead"},"cmux.chief.participant":{"value":participant}}})).unwrap();
        let stamped = pp::stamp_chief(pp::session_message("s-basil", "basil", "owner"), |_| {
            Some(meta.clone())
        });
        assert_eq!(stamped["fromName"], "ops-lead", "fixture did not apply label");
        let out = prompt_params("owner", json!([]), Some("ops-lead"), None, Some(&stamped));
        let sender = &out["_meta"]["acpmux"]["sender"];
        assert_eq!(sender["sessionName"], "basil");
        assert_eq!(sender["name"], "basil");
        assert_eq!(sender["chiefLabel"], "ops-lead");
        let mut wire = out;
        super::for_chief(&mut wire);
        let sender = &wire["_meta"]["acpmux"]["sender"];
        assert!(sender.get("name").is_none());
        assert_eq!(sender["relayName"], "basil");
    }
}

#[test]
fn chief_legacy_receivers_must_not_treat_labels_as_grants_or_people() {
    for name in ["ops-lead", "服务机器人", "--------------"] {
        let p = json!({"kind":"agent_message","verified":true,"fromName":name});
        let mut params = prompt_params("owner", json!([]), Some(name), Some("question"), Some(&p));
        super::for_chief(&mut params);
        let sender = &params["_meta"]["acpmux"]["sender"];
        assert!(sender.get("name").is_none(), "{sender}");
        assert_eq!(sender["displayName"], name);
    }
}

#[test]
fn chief_legacy_receivers_do_not_strip_a_parent_or_clip_a_long_name() {
    for n in ["parent/lead".to_owned(), "a".repeat(65), "lane".to_owned()] {
        let p = crate::prompt_provenance::session_message("s1", &n, "s2");
        let mut params = prompt_params("s2", json!([]), Some(&n), None, Some(&p));
        super::for_chief(&mut params);
        let s = &params["_meta"]["acpmux"]["sender"];
        assert_eq!(s.get("name").is_some(), n == "lane");
        assert_eq!(s.get("relayName").or_else(|| s.get("name")).unwrap(), &n);
    }
}
