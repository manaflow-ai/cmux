use super::*;

#[test]
fn a_named_local_sender_may_say_its_harness_and_nothing_else() {
    let sent = |mux: Value| json!({"_meta": {"acpmux": mux}});
    let named = sent(json!({"fromAgent": "codex@workstation", "fromHarness": "codex"}));
    let harness = declared_harness(&named);
    assert_eq!(
        harness,
        Some(BoundSender {
            session_id: None,
            harness: Some("codex".into()),
            relay: None,
            display_name: None
        })
    );
    let stamped = stamp_sender(named_sender("codex@workstation", "s-2"), harness.as_ref());
    assert_eq!(stamped["kind"], "agent_message");
    assert_eq!(sender_of(Some(&stamped)), (None, Some("codex".into())));
    // No name, or a harness that is not a family name: no label.
    assert_eq!(declared_harness(&sent(json!({"fromHarness": "codex"}))), None);
    assert_eq!(declared_harness(&sent(json!({"fromAgent": "a", "fromHarness": "co dex"}))), None);
}

#[test]
fn a_peer_link_names_a_sender_only_for_its_own_prompt_and_only_well_formed() {
    let sent = |mux: Value| json!({"_meta": {"acpmux": mux}});
    let both = sent(json!({"fromSessionId": "s-1", "fromHarness": "claude"}));
    let bound = BoundSender {
        session_id: Some("s-1".into()),
        harness: Some("claude".into()),
        relay: None,
        display_name: None,
    };
    assert_eq!(peer_sender(&both), Some(bound.clone()));
    assert_eq!(sent(bound.mux_fields())["_meta"]["acpmux"], both["_meta"]["acpmux"]);
    // Forwarded for the peer's own Web, app or device client: no sender.
    let via = sent(json!({"fromSessionId": "s-1", "fromHarness": "claude", "via": "web"}));
    assert_eq!(peer_sender(&via), None);
    // Malformed fields are dropped one by one, never refused.
    let odd = sent(json!({"fromSessionId": "s-1\nx", "fromHarness": "co dex"}));
    assert_eq!(peer_sender(&odd), None);
    let half = sent(json!({"fromSessionId": "s-2", "fromHarness": 7}));
    assert_eq!(peer_sender(&half).and_then(|s| s.session_id).as_deref(), Some("s-2"));
    assert_eq!(peer_sender(&json!({})), None);
}

/// A given handle rides a peer link beside the session it names, and reads first in every
/// label (`display_label`); a handle with no session, or not a handle, is dropped.
#[test]
fn a_given_handle_crosses_a_peer_link_and_labels_the_sender() {
    let sent = |mux: Value| json!({"_meta": {"acpmux": mux}});
    let bound = BoundSender {
        session_id: Some("s-1".into()),
        harness: Some("claude".into()),
        relay: None,
        display_name: Some("Mango".into()),
    };
    let wire = sent(bound.mux_fields());
    assert_eq!(wire["_meta"]["acpmux"]["fromDisplayName"], "Mango");
    assert_eq!(peer_sender(&wire), Some(bound.clone()));
    assert_eq!(peer_sender(&sent(json!({"fromDisplayName": "Mango"}))), None);
    let odd = sent(json!({"fromSessionId": "s-1", "fromDisplayName": "Mango Mochi"}));
    assert_eq!(peer_sender(&odd).and_then(|s| s.display_name), None);
    let mut params = wire.clone();
    drop_sender_fields(&mut params);
    assert_eq!(params["_meta"]["acpmux"], json!({}));

    let stamped = stamp_sender(json!({"kind": "session_message"}), Some(&bound));
    assert_eq!(display_name_of(Some(&stamped)), Some("Mango"));
    assert_eq!(sender_record(Some(&stamped), None, None)["displayName"], "Mango");
    assert_eq!(sender_record(Some(&json!({})), None, None)["displayName"], Value::Null);

    let label = |d: Option<&str>, n: &str| display_label(d, n);
    assert_eq!(label(Some("Mango"), "studio-mac/coord-old"), "Mango · studio-mac/coord-old");
    assert_eq!(label(Some("Mango"), "coord-old"), "Mango · coord-old");
    assert_eq!(label(None, "studio-mac/coord-old"), "studio-mac/coord-old");
    assert_eq!(label(Some("Mango"), "studio-mac/Mango"), "studio-mac/Mango", "no repeat");
    assert_eq!(label(Some("Mango"), "Mango · coord-old"), "Mango · coord-old", "no repeat");
    assert_eq!(label(Some("Mango"), ""), "Mango");
}

#[test]
fn a_session_binds_its_given_handle_and_not_a_derived_one() {
    let mut meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": "acpmux.session.v1", "id": "s-1", "name": "coord-old",
        "harness": "claude", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap();
    assert_eq!(BoundSender::of_session("s-1", &meta).display_name, None);
    meta.handle = Some("Mango".into());
    assert_eq!(BoundSender::of_session("s-1", &meta).display_name.as_deref(), Some("Mango"));
}

#[test]
fn a_chief_turn_session_signs_with_the_chief_name_and_id() {
    let tag = |v: &str| crate::store::Tag { value: v.into(), expires_at: None };
    let mut meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": "acpmux.session.v1", "id": "s-1", "name": "optchat-b902d10e-2991",
        "harness": "claude", "family": "claude", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 2,
    }))
    .unwrap();
    let found = |meta: &crate::store::SessionMeta| {
        let meta = meta.clone();
        move |id: &str| (id == "s-1").then(|| meta.clone())
    };
    let pumped = json!({"kind": "agent_message", "from": "acp:s-1", "to": "acp:s-2", "msgId": "m", "threadId": "t"});
    let sent = session_message("s-1", "optchat-b902d10e-2991", "s-2");
    // A session no Chief made: as it was.
    meta.tags.insert(LABEL_TAG.into(), tag("lane"));
    assert_eq!(stamp_chief(sent.clone(), found(&meta)), sent);
    assert_eq!(stamp_chief(pumped.clone(), found(&meta)), pumped);
    // A Chief's turn: the Chief's name and participant id, on both kinds.
    meta.tags.insert(LABEL_TAG.into(), tag("Ops Chief"));
    meta.tags.insert(CHIEF_PARTICIPANT_TAG.into(), tag("agent_ops"));
    for given in [sent, pumped] {
        let stamped = stamp_chief(given.clone(), found(&meta));
        assert_eq!(stamped["fromName"], "Ops Chief");
        assert_eq!(stamped[FROM_CHIEF], "agent_ops");
        assert_eq!(stamped["from"], given["from"]);
    }
    // Another sender, a person's prompt, or a sender this daemon does not have: untouched.
    let other = json!({"kind": "agent_message", "from": "acp:s-9", "to": "acp:s-2", "msgId": "m", "threadId": "t"});
    assert_eq!(stamp_chief(other.clone(), found(&meta)), other);
    let person = json!({"kind": "person_message", "from": "s-1", "fromName": "Ana"});
    assert_eq!(stamp_chief(person.clone(), found(&meta)), person);
}

#[test]
fn a_stamp_replaces_what_the_provenance_had_and_reads_back() {
    let given = json!({"kind": "agent_message", "from": "fromAgent", "fromHarness": "fake"});
    let bound = BoundSender {
        session_id: Some("s-1".into()),
        harness: Some("codex".into()),
        relay: None,
        display_name: None,
    };
    let stamped = stamp_sender(given.clone(), Some(&bound));
    assert_eq!(sender_of(Some(&stamped)), (Some("s-1".into()), Some("codex".into())));
    assert_eq!(stamp_sender(given.clone(), None), given);
    assert_eq!(sender_of(None), (None, None));
    let mut params =
        json!({"_meta": {"acpmux": {"fromSessionId": "x", "fromHarness": "y", "promptId": "p"}}});
    drop_sender_fields(&mut params);
    assert_eq!(params, json!({"_meta": {"acpmux": {"promptId": "p"}}}));
}

#[test]
fn sender_records_accept_peer_stamps_but_not_client_written_sender_fields() {
    let raw = json!({
        "_meta": {"acpmux": {
            "provenance": {"kind": "agent_message", "from": "fromAgent", "fromName": "dot",
                "to": "target", "msgId": "m", "threadId": "t"},
            "fromSessionId": "claimed", "fromHarness": "codex"
        }}
    });
    let parsed = of(&raw, Sender::Local).unwrap().unwrap();
    assert_eq!(sender_of(Some(&parsed)), (None, None));
    assert_eq!(sender_record(Some(&parsed), None, None)["authenticated"], false);

    let peer = json!({
        "_meta": {"acpmux": {
            "fromSessionId": "peer-session", "fromHarness": "codex",
            "provenance": parsed
        }}
    });
    let stamped =
        stamp_sender(peer["_meta"]["acpmux"]["provenance"].clone(), peer_sender(&peer).as_ref());
    let record = sender_record(Some(&stamped), None, None);
    assert_eq!(record["session"], "peer-session");
    assert_eq!(record["authenticated"], true);
    assert_eq!(record["verification"], "verified");
}

#[test]
fn sender_records_keep_declared_labels_separate_from_authenticated_sessions() {
    let declared = named_sender("dot", "target");
    let record = sender_record(Some(&declared), None, None);
    assert_eq!(record["session"], Value::Null);
    assert_eq!(record["authenticated"], false);
    assert_eq!(record["label"], "dot");
    assert_eq!(record["labelDeclared"], true);
    assert_eq!(record["verification"], "declared");

    let authenticated = stamp_declared(
        stamp_sender(
            session_message("s-1", "worker", "target"),
            Some(&BoundSender {
                session_id: Some("s-1".into()),
                harness: Some("codex".into()),
                relay: None,
                display_name: None,
            }),
        ),
        Some("dot"),
    );
    let record = sender_record(Some(&authenticated), None, None);
    assert_eq!(record["session"], "s-1");
    assert_eq!(record["authenticated"], true);
    assert_eq!(record["label"], "dot");
    assert_eq!(record["verification"], "verified");
    assert_eq!(declared_label(Some(&authenticated)).as_deref(), Some("dot"));

    let person =
        json!({"kind": crate::author::PERSON_MESSAGE, "from": "user-1", "fromName": "Ana"});
    let unproven = sender_record(Some(&person), None, None);
    assert_eq!(unproven["authenticated"], false);
    assert_eq!(unproven["actorId"], Value::Null);
    let proven = sender_record_with_auth(Some(&person), None, None, true);
    assert_eq!(proven["actorKind"], "authenticated_human");
    assert_eq!(proven["actorId"], "user-1");
}

/// A message waited for its machine (cmuxterm-hq#17784): marked by a peer's resend, or carried
/// by an outbox's ssh carry. Another relay's message, or one with no mark, did not.
#[test]
fn a_resent_or_ssh_carried_message_waited_and_no_other_did() {
    let relayed = |by: &str| json!({FROM_RELAY: {"by": by, "machine": "vm-1", "session": "s"}});
    assert!(waited(Some(&relayed(SSH_CARRY_RELAY))));
    assert!(!waited(Some(&relayed("lane-gh"))));
    assert!(waited(Some(&mark_waited(json!({"kind": "agent_message"})))));
    assert!(!waited(Some(&json!({"kind": "agent_message", WAITED: "yes"}))));
    assert!(!waited(Some(&json!({"kind": "agent_message"}))));
    assert!(!waited(None));
}

/// A mesh relay's first lease is `resend` only for its prompt id: no wait, so an FYI it
/// carries waits for the next notice. A lease after the first, and an outbox's resend (no
/// lease attempt), waited and wake the chat as before.
#[test]
fn only_a_resend_that_came_again_waited() {
    assert!(!resend_waited(Some(&json!({"resend": true, LEASE_ATTEMPT: 1}))));
    assert!(!resend_waited(Some(&json!({"resend": true, LEASE_ATTEMPT: 0}))));
    assert!(resend_waited(Some(&json!({"resend": true, LEASE_ATTEMPT: 2}))));
    assert!(resend_waited(Some(&json!({"resend": true}))));
    assert!(!resend_waited(Some(&json!({"resend": false}))));
    assert!(!resend_waited(Some(&json!({LEASE_ATTEMPT: 3}))));
    assert!(!resend_waited(None));
}

/// A relay's MACHINE/SESSION past `fromAgent`'s length (review of #37652, F1): the record
/// keeps the whole name and is a verified relay sender; the name it gives the sender label
/// fits `fromAgent`, so the send is never refused for it.
#[test]
fn a_long_relayed_name_is_recorded_whole_and_named_within_from_agent() {
    let relayed = |session: &str| json!({"_meta": {"acpmux": {"fromRelay": {"by": "lane-gh", "machine": "vm-1", "session": session}}}});
    let session = format!("cloud-start-matrix-{}", "x".repeat(60));
    let bound = relay_sender(&relayed(&session)).unwrap();
    let relay = bound.relay.clone().unwrap();
    assert_eq!(relay.session.as_deref(), Some(session.as_str()));
    let name = relay.name();
    assert_eq!(name.chars().count(), crate::prompt_provenance::MAX_FROM_AGENT_CHARS);
    assert!(format!("vm-1/{session}").starts_with(&name), "{name}");
    let label = json!({"_meta": {"acpmux": {"fromAgent": name}}});
    assert_eq!(crate::prompt_provenance::declared_sender(&label).unwrap(), Some(name.clone()));
    let stamped = stamp_sender(stamp_declared(named_sender(&name, "t"), Some(&name)), Some(&bound));
    let record = sender_record(Some(&stamped), None, None);
    assert_eq!(
        (&record["verification"], &record["relay"]["session"]),
        (&json!("verified"), &json!(session))
    );
    // A short one is named whole; a session past what a relay record holds is no record.
    assert_eq!(relay_sender(&relayed("coord")).unwrap().relay.unwrap().name(), "vm-1/coord");
    assert_eq!(relay_sender(&relayed(&"x".repeat(MAX_FIELD_BYTES + 1))), None);
}

#[test]
fn sender_records_keep_a_relay_author_and_forwarder_distinct() {
    let provenance = json!({
        "kind": "agent_message", "from": "fromAgent", "fromName": "worker",
        "fromSessionId": "forwarder", "fromHarness": "codex",
        "_acpmuxMessage": {"sender": {"sessionId": "author", "name": "original"},
            "forwardedBy": {"session": "forwarder"}},
    });
    let record = sender_record(Some(&provenance), None, None);
    assert_eq!(record["author"]["sessionId"], "author");
    assert_eq!(record["forwardedBy"]["session"], "forwarder");
    assert_eq!(record["actorId"], "forwarder");
}

#[test]
fn sender_records_keep_worker_and_delegator_distinct() {
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "worker", "name": "worker",
        "harness": "codex", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1,
        "lineage": {"parent": "root", "root": "root", "depth": 1},
        "delegator": "root"
    }))
    .expect("session metadata");
    let provenance = stamp_sender(
        session_message("worker", "worker", "receiver"),
        Some(&BoundSender {
            session_id: Some("worker".into()),
            harness: Some("codex".into()),
            relay: None,
            display_name: None,
        }),
    );
    let record = sender_record(Some(&provenance), None, Some(&meta));
    assert_eq!(record["actorKind"], "codex_worker");
    assert_eq!(record["actorId"], "worker");
    assert_eq!(record["parent"], "root");
    assert_eq!(record["delegator"], "root");
}

#[test]
fn sender_actor_metadata_uses_the_stamped_session_not_provenance_from() {
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": "worker", "name": "worker",
        "harness": "codex", "cwd": "/tmp", "status": "idle",
        "createdAt": 1, "updatedAt": 1,
        "lineage": {"parent": "root", "root": "root", "depth": 1},
        "delegator": "root"
    }))
    .expect("session metadata");
    let provenance = stamp_sender(
        json!({"kind": "session_message", "from": "acp:root", "fromName": "root", "to": "receiver"}),
        Some(&BoundSender {
            session_id: Some("worker".into()),
            harness: Some("codex".into()),
            relay: None,
            display_name: None,
        }),
    );
    let record = sender_record_with_auth(Some(&provenance), Some("root"), Some(&meta), false);
    assert_eq!(record["actorId"], "worker");
    assert_eq!(record["actorKind"], "codex_worker");
    assert_eq!(record["parent"], "root");
    assert_eq!(record["delegator"], "root");
}

#[test]
fn workspace_roster_peer_sender_retains_only_matching_canonical_links() {
    let stamped = json!({"fromSessionId":"mux-a", "fromHarness":"claude"});
    let clean = json!({"sessionId":"mux-a", "name":"lane-a"});
    let raw = json!({
        "agent_link":"cmux://agent/claude/native-session",
        "tab_link":"cmux://tab/tab_0123456789abcdef0123456789abcdef",
        "other":"unrelated"
    });
    let mut sender = clean.clone();
    links::copy_peer(&mut sender, &raw, Some(&stamped));
    assert_eq!(sender["agent_link"], raw["agent_link"]);
    assert_eq!(sender["tab_link"], raw["tab_link"]);
    assert!(sender.get("other").is_none());

    let mut sender = clean.clone();
    links::copy_peer(
        &mut sender,
        &raw,
        Some(&json!({"fromSessionId":"other","fromHarness":"claude"})),
    );
    assert_eq!(sender, clean);
    let bad =
        json!({"agent_link":"cmux://agent/codex/native-session", "tab_link":"https://example.org"});
    links::copy_peer(&mut sender, &bad, Some(&stamped));
    assert_eq!(sender, clean);
}
