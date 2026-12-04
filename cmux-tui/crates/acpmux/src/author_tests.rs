use super::*;

fn with(author: Value) -> Value {
    json!({"_meta": {"acpmux": {"author": author}}})
}

#[test]
fn an_author_is_read_checked_and_stamped() {
    assert_eq!(author(&json!({})).unwrap(), None);
    assert_eq!(author(&with(Value::Null)).unwrap(), None);
    let ana = author(&with(json!({"id": "tailnet:ana@example.com", "name": "Ana",
        "login": "ana@example.com", "node": "ana-mbp", "role": "dropped"})))
    .unwrap()
    .unwrap();
    assert_eq!(
        ana.provenance(),
        json!({"kind": "person_message", "from": "tailnet:ana@example.com", "fromName": "Ana",
               "login": "ana@example.com", "node": "ana-mbp"})
    );
    let bo = author(&with(json!({"id": "user_42", "name": "Bo"}))).unwrap().unwrap();
    assert_eq!(
        bo.provenance(),
        json!({"kind": "person_message", "from": "user_42", "fromName": "Bo"})
    );
    assert_eq!(of_provenance(Some(&bo.provenance())), Some("user_42"));
    assert!(!bo.awaits_owner);
    let guest = author(&with(json!({"id": "guest:k3x9", "name": "Cy", "approval": "owner"})))
        .unwrap()
        .unwrap();
    assert!(guest.awaits_owner, "a link guest's prompt waits for the owner");
    let theirs = guest.provenance();
    assert_eq!(
        theirs,
        json!({"kind": "person_message", "from": "guest:k3x9", "fromName": "Cy",
               "approval": "owner"})
    );
    assert!(awaits_owner(Some(&theirs)) && !awaits_owner(Some(&bo.provenance())));
    let null = author(&with(json!({"id": "user_42", "name": "Bo", "approval": null})));
    assert!(!null.unwrap().unwrap().awaits_owner);
    // A link guest as `cmux-tui-core` binds one (`guest:<share_id>.<guest_id>`, base64url),
    // and one whose sender left `approval` off: both wait for the owner.
    for raw in [
        json!({"id": "guest:Ab-_9xYz012345678901.q-_Z0aB1cD2", "name": "Theo",
               "approval": "owner"}),
        json!({"id": "guest:Ab-_9xYz012345678901.q-_Z0aB1cD2", "name": "Theo"}),
        json!({"id": "guest:Ab-_9xYz012345678901.q-_Z0aB1cD2", "name": "Theo",
               "approval": null}),
    ] {
        let guest = author(&with(raw.clone())).unwrap().unwrap();
        assert!(guest.awaits_owner, "a link guest's prompt ran unapproved: {raw}");
        assert_eq!(guest.provenance()["approval"], APPROVAL_OWNER, "{raw}");
    }
    // A guest's record that names no approval (an older writer) still waits on restore.
    let unmarked = json!({"kind": "person_message", "from": "guest:k3x9", "fromName": "Cy"});
    assert!(awaits_owner(Some(&unmarked)));
    assert!(!awaits_owner(Some(&json!({"kind": "agent_message", "from": "guest:k3x9"}))));
    assert_eq!(of_provenance(Some(&json!({"kind": "agent_message", "from": "acp:x"}))), None);
    assert_eq!(of_provenance(None), None);
    let named = |p: Value| listed(Some(&p)).map(|a| (a.id, a.name));
    assert_eq!(named(bo.provenance()), Some(("user_42".into(), "Bo".into())));
    assert_eq!(
        named(json!({"kind": "person_message", "from": "user_7"})),
        Some(("user_7".into(), "user_7".into())),
        "a record with no name lists the id"
    );
    assert_eq!(named(json!({"kind": "agent_message", "from": "acp:x", "fromName": "b"})), None);
    assert!(listed(None).is_none());
    for bad in [
        json!("tailnet:ana"),
        json!({"name": "Ana"}),
        json!({"id": "tailnet:ana"}),
        json!({"id": "ana", "name": "Ana"}),
        json!({"id": "tailnet:", "name": "Ana"}),
        json!({"id": "tailnet:a b", "name": "Ana"}),
        json!({"id": format!("user_{}", "x".repeat(MAX_FIELD_BYTES)), "name": "Ana"}),
        json!({"id": "user_1", "name": "n".repeat(MAX_NAME_CHARS + 1)}),
        json!({"id": "user_1", "name": "Ana\u{202E}nimda"}),
        json!({"id": "user_1", "name": "Ana", "node": "a\nb"}),
        json!({"id": "user_1", "name": " "}),
        json!({"id": "user_1", "name": "Ana", "login": 7}),
        json!({"id": "guest:", "name": "Cy"}),
        json!({"id": "guest:a b", "name": "Cy"}),
        json!({"id": "user_1", "name": "Ana", "approval": "anyone"}),
        json!({"id": "user_1", "name": "Ana", "approval": true}),
        json!({"id": "user_1", "name": "Ana", "avatar": "http://example.com/a.png"}),
        json!({"id": "user_1", "name": "Ana", "avatar": "https://"}),
        json!({"id": "user_1", "name": "Ana", "avatar": "https://x/a b.png"}),
        json!({"id": "user_1", "name": "Ana", "avatar": "https://x/\u{200B}.png"}),
        json!({"id": "user_1", "name": "Ana",
               "avatar": format!("https://x/{}", "a".repeat(MAX_AVATAR_BYTES))}),
    ] {
        let e = author(&with(bad.clone())).expect_err(&bad.to_string());
        assert_eq!(e.data.unwrap()["reason"], "author.value_refused", "{bad}");
    }
}

#[test]
fn only_an_explicit_driver_skips_the_hold_through_queue_restore() {
    for (role, held) in [("view", true), ("talk", true), ("future", true), ("drive", false)] {
        let guest = author(&with(json!({"id": "guest:s.g", "name": "Sam", "role": role})))
            .unwrap()
            .unwrap();
        assert_eq!(guest.awaits_owner, held, "{role}");
        assert_eq!(awaits_owner(Some(&guest.provenance())), held, "{role}");
    }
    let held = author(&with(json!({"id": "guest:s.g", "name": "Sam", "role": "drive",
        "approval": "owner"})))
    .unwrap()
    .unwrap();
    assert!(held.awaits_owner && awaits_owner(Some(&held.provenance())));
}

/// A signed-in guest's picture rides its author into the provenance (`fromAvatar`) and the
/// queue listing (`avatar`); the agent reads who sent a person's prompt, never the owner's.
#[test]
fn a_persons_avatar_reaches_the_provenance_and_the_agent_reads_their_name() {
    let url = "https://lh3.example.com/a/photo.png?sz=96";
    let guest = author(&with(json!({"id": "guest:s1.g1", "name": "Cy", "approval": "owner",
        "role": "talk", "avatar": url})))
    .unwrap()
    .unwrap();
    assert_eq!(guest.avatar.as_deref(), Some(url));
    let theirs = guest.provenance();
    assert_eq!(
        theirs,
        json!({"kind": "person_message", "from": "guest:s1.g1", "fromName": "Cy",
               "fromAvatar": url, "approval": "owner"})
    );
    assert!(awaits_owner(Some(&theirs)), "a guest's prompt with a picture is still held");
    let shown = listed(Some(&theirs)).unwrap();
    assert_eq!((shown.name.as_str(), shown.avatar.as_deref()), ("Cy", Some(url)));
    let json = serde_json::to_value(&shown).unwrap();
    assert_eq!(json, json!({"id": "guest:s1.g1", "name": "Cy", "avatar": url}));
    // None: the field is left out, as an older daemon's listing has none.
    let plain = listed(Some(&json!({"kind": "person_message", "from": "user_1"}))).unwrap();
    assert_eq!(serde_json::to_value(&plain).unwrap(), json!({"id": "user_1", "name": "user_1"}));
    // A record with a bad picture lists none rather than passing it on.
    let bad = json!({"kind": "person_message", "from": "user_1", "fromAvatar": "javascript:x"});
    assert_eq!(listed(Some(&bad)).unwrap().avatar, None);
    assert_eq!(
        agent_label(Some(&theirs)),
        Some(json!({"type": "text",
            "text": "[Message from Cy, a guest in this shared chat]"}))
    );
    let bo = json!({"kind": "person_message", "from": "tailnet:bo@example.com", "fromName": "Bo"});
    assert_eq!(
        agent_label(Some(&bo)).unwrap()["text"],
        "[Message from Bo, a participant in this shared chat]"
    );
    assert_eq!(agent_label(None), None, "the owner's own prompt");
    assert_eq!(agent_label(Some(&json!({"kind": "agent_message", "from": "acp:x"}))), None);
}

#[test]
fn only_the_sender_may_change_a_prompt() {
    let not_author = |r: Result<(), RpcError>| r.unwrap_err().data.unwrap()["reason"].clone();
    assert!(may_change(None, Some("user_1")).is_ok(), "the hub's own change");
    assert!(may_change(Some(Some("user_1")), Some("user_1")).is_ok());
    assert!(may_change(Some(None), None).is_ok(), "the owner, the owner's");
    assert_eq!(not_author(may_change(Some(None), Some("user_1"))), "queue.not_author");
    assert_eq!(not_author(may_change(Some(Some("user_2")), Some("user_1"))), "queue.not_author");
    assert_eq!(not_author(may_change(Some(Some("user_1")), None)), "queue.not_author");
}

#[test]
fn a_restored_persons_prompt_takes_no_supersede_key() {
    let person = json!({"kind": PERSON_MESSAGE, "from": "user_1", "fromName": "Ana"});
    let keyed = json!({"supersede": "status", "_meta": {"provenance": person}});
    assert_eq!(restored_supersede(&keyed), None);
    let agent = json!({"supersede": "status", "_meta": {"provenance": {"kind": "agent_message"}}});
    assert_eq!(restored_supersede(&agent), Some("status"));
    assert_eq!(restored_supersede(&json!({"supersede": "status"})), Some("status"));
    assert_eq!(restored_supersede(&json!({})), None);
}

#[test]
fn a_persons_answer_adds_id_and_name_beside_a_devices() {
    let ana = Author {
        id: "user_1".into(),
        name: "Ana".into(),
        login: None,
        node: None,
        avatar: None,
        awaits_owner: false,
        owner_login: false,
    };
    let device = json!({"device": "phone-1", "feedItem": "f-1"});
    assert_eq!(answered_by(None, None), None);
    assert_eq!(answered_by(Some(device.clone()), None), Some(device.clone()));
    assert_eq!(answered_by(None, Some(&ana)), Some(json!({"id": "user_1", "name": "Ana"})));
    assert_eq!(
        answered_by(Some(device), Some(&ana)),
        Some(json!({"device": "phone-1", "feedItem": "f-1", "id": "user_1", "name": "Ana"}))
    );
}

#[test]
fn with_auto_cloud_off_a_members_prompt_runs_as_before() {
    let bo = author(&with(json!({"id": "user_42", "name": "Bo"}))).unwrap();
    let bo = on_owner_login(bo, || false).unwrap();
    assert!(!bo.awaits_owner && !bo.owner_login);
    let provenance = bo.provenance();
    assert!(!awaits_owner(Some(&provenance)));
    assert!(!owner_login(Some(&provenance)));
    assert_eq!(provenance, json!({"kind": "person_message", "from": "user_42", "fromName": "Bo"}));
}

#[test]
fn with_auto_cloud_on_every_persons_prompt_waits_for_the_owner_on_the_owners_login() {
    let member = author(&with(json!({"id": "tailnet:bo@example.com", "name": "Bo"}))).unwrap();
    let drive = author(&with(json!({"id": "guest:k3x9", "name": "Cy", "role": "drive"}))).unwrap();
    for person in [member, drive] {
        let person = on_owner_login(person, || true).unwrap();
        assert!(person.awaits_owner && person.owner_login, "{person:?}");
        let provenance = person.provenance();
        assert!(awaits_owner(Some(&provenance)), "{provenance}");
        assert!(owner_login(Some(&provenance)), "{provenance}");
        assert_eq!(provenance["approval"], "owner");
        assert_eq!(provenance["hold"], OWNER_LOGIN);
    }
    assert!(OWNER_LOGIN_HINT.contains("start your own Cloud chat"));
}

#[test]
fn the_owners_own_prompt_never_reads_the_setting() {
    assert_eq!(on_owner_login(None, || panic!("read for the owner")), None);
}

#[test]
fn a_forwarded_owner_login_hold_is_kept_and_a_bad_one_refused() {
    // The forwarding daemon had `cloud.autoCloud` on; this one may not.
    let held =
        author(&with(json!({"id": "user_42", "name": "Bo", "hold": "owner_login"}))).unwrap();
    let held = on_owner_login(held, || false).unwrap();
    assert!(held.awaits_owner && held.owner_login);
    let refused = author(&with(json!({"id": "user_42", "name": "Bo", "hold": "later"})));
    assert!(refused.is_err());
}

#[test]
fn a_held_prompt_names_its_owner_login_hold_on_the_answer_and_to_a_peer() {
    let mut forwarded = serde_json::Map::new();
    mark_forward_hold(&mut forwarded, Some(true));
    assert_eq!(Value::Object(forwarded), json!({"approval": "owner", "hold": OWNER_LOGIN}));
    let mut guest = serde_json::Map::new();
    mark_forward_hold(&mut guest, Some(false));
    assert_eq!(Value::Object(guest), json!({"approval": "owner"}));
    assert_eq!(forward_hold(false, &json!({})).unwrap(), (None, false));
    let held = json!({"kind": "person_message", "from": "user_42", "fromName": "Bo",
        "approval": "owner", "hold": OWNER_LOGIN});
    let mut accepted = json!({"queued": true});
    mark_awaiting(&mut accepted, Some(&held));
    assert_eq!(accepted["awaitingOwner"], true);
    assert_eq!(accepted["ownerLogin"], OWNER_LOGIN_HINT);
    let mut plain = json!({"queued": true});
    mark_awaiting(&mut plain, None);
    assert_eq!(plain, json!({"queued": true, "awaitingOwner": true}));
}
