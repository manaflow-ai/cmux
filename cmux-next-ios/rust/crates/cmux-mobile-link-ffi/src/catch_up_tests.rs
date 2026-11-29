use super::*;

#[test]
fn a_request_and_its_reply_round_trip_through_kept_cursors() {
    let catch_up = PhoneCatchUp::open(None);
    let args: Value = serde_json::from_str(&catch_up.foreground_request(CatchUpAsk {
        on_screen_chat: Some("a".into()),
        known_json: Some(r#"{"tree_revision":"r1"}"#.into()),
        capabilities: vec!["page-tabs-v1".into()],
        chats: vec![CatchUpChatAsk { session_id: "a".into(), last_seq: Some(4) }],
        budget_bytes: 0,
    }))
    .unwrap();
    assert_eq!(args["workspaces"]["known"]["tree_revision"], "r1");
    assert_eq!(args["chats"][0]["lastSeq"], 4);

    let reply = br#"{"v":1,"workspaces":{"unchanged":true},
            "chatList":{"listEpoch":"E","listSeq":9,"sessions":[]},
            "chats":[{"sessionId":"a","events":[],"lastSeq":6,"pageThrough":6,"hasMore":false}],
            "cut":["chats:b"],"cutWhy":{"chats:b":"budget"}}"#;
    let answer = catch_up.apply(reply.to_vec(), 1).unwrap();
    assert_eq!(answer.tree, Some(CatchUpTree::Unchanged));
    assert_eq!(answer.chats[0].through_seq, Some(6));
    assert_eq!(answer.cut, vec![CatchUpCut { name: "chats:b".into(), reason: "budget".into() }]);

    // The kept bytes carry the list cursor into the next request.
    let next = PhoneCatchUp::open(Some(catch_up.encode()));
    let args: Value = serde_json::from_str(&next.foreground_request(CatchUpAsk {
        on_screen_chat: None,
        known_json: None,
        capabilities: vec![],
        chats: vec![CatchUpChatAsk { session_id: "a".into(), last_seq: None }],
        budget_bytes: 0,
    }))
    .unwrap();
    assert_eq!(args["chatList"], serde_json::json!({"afterSeq": 9, "listEpoch": "E"}));
    assert_eq!(args["chats"][0]["lastSeq"], 6);
    assert!(catch_up.apply(b"nope".to_vec(), 2).is_err());
    assert!(catch_up_falls_back("unknown_service".into()));
    assert!(!catch_up_falls_back("timeout".into()));
}

#[test]
fn a_relay_catch_up_resumes_where_the_mac_said_and_moves_the_same_cursors() {
    use base64::Engine as _;
    use cmux_relay_snapshot::{Position, delta, seal};
    let mac = p256::ecdsa::SigningKey::random(&mut rand_core::OsRng);
    let phone = p256::SecretKey::random(&mut rand_core::OsRng);
    let catch_up = PhoneCatchUp::open(None);
    // No relay position yet: nothing to ask.
    assert_eq!(catch_up.relay_request("mac".into(), "ph".into(), vec!["a".into()], 0), None);
    catch_up.apply(br#"{"v":1,"relay":{"chat/a":{"epoch":2,"seq":5}}}"#.to_vec(), 1).unwrap();
    let call = catch_up.relay_request("mac".into(), "ph".into(), vec!["a".into()], 0).unwrap();
    assert_eq!(call.path, "/v1/relay-cache/mac/catch-up?deviceId=ph");
    let body: Value = serde_json::from_str(&call.body).unwrap();
    assert_eq!(body["surfaces"], serde_json::json!([{"surface": "chat/a", "after": {"epoch": 2, "seq": 5}}]));

    let page = br#"{"sessionId":"a","events":[],"lastSeq":9,"pageThrough":9,"hasMore":false}"#;
    let sealed =
        seal(&mac, &phone.public_key(), &delta::delta_stream("chat/a"), Position { epoch: 2, seq: 6 }, page)
            .unwrap();
    let reply = serde_json::json!({"fromRelay": true, "cut": [], "surfaces": [{"surface": "chat/a",
        "sealed": [base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(sealed)], "head": {"epoch": 2, "seq": 6}}]});
    let source = p256::PublicKey::from(mac.verifying_key()).to_sec1_bytes().to_vec();
    let got = catch_up
        .relay_apply(
            "mac".into(),
            "ph".into(),
            reply.to_string().into_bytes(),
            RelaySoftwareKey::from_scalar(phone.to_bytes().to_vec()).unwrap(),
            source.clone(),
            2,
        )
        .unwrap();
    assert_eq!(got.answers.len(), 1);
    assert_eq!(got.answers[0].chats[0].through_seq, Some(9));
    assert_eq!(
        got.acks,
        vec![RelayCall {
            path: "/v1/relay-cache/mac/ack?deviceId=ph&stream=chat%2Fa".into(),
            body: r#"{"through":{"epoch":2,"seq":6}}"#.into(),
        }]
    );
    // The same cursor a Mac reply moves, and the relay position kept.
    let next = PhoneCatchUp::open(Some(catch_up.encode()));
    next.relay_restore(catch_up.relay_encode());
    let args: Value = serde_json::from_str(&next.foreground_request(CatchUpAsk {
        on_screen_chat: None,
        known_json: None,
        capabilities: vec![],
        chats: vec![CatchUpChatAsk { session_id: "a".into(), last_seq: None }],
        budget_bytes: 0,
    }))
    .unwrap();
    assert_eq!(args["chats"][0]["lastSeq"], 9);
    let body: Value = serde_json::from_str(
        &next.relay_request("mac".into(), "ph".into(), vec!["a".into()], 0).unwrap().body,
    )
    .unwrap();
    assert_eq!(body["surfaces"][0]["after"]["seq"], 6);
    assert!(
        catch_up
            .relay_apply(
                "mac".into(),
                "ph".into(),
                b"{}".to_vec(),
                RelaySoftwareKey::from_scalar(phone.to_bytes().to_vec()).unwrap(),
                source,
                3
            )
            .is_err()
    );
    assert!(RelaySoftwareKey::from_scalar(vec![1; 3]).is_err());
}
