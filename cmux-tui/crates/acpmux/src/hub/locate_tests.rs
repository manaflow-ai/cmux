use super::*;

fn link(text: &str) -> AgentLink {
    crate::agent_link::find(text).unwrap().unwrap()
}

fn rows() -> Vec<Value> {
    vec![
        json!({"sessionId": "m1", "qualifiedSessionId": "local/m1", "agentSessionId": "a1",
               "name": "review", "family": "claude", "harness": "claude"}),
        json!({"sessionId": "m2", "qualifiedSessionId": "hb/m2", "agentSessionId": "a2",
               "name": "hb/builder", "family": "codex", "harness": "codex", "peer": "hb"}),
        json!({"sessionId": "m3", "qualifiedSessionId": "hb/m3", "agentSessionId": "a1",
               "name": "hb/review", "family": "claude", "harness": "claude", "peer": "hb",
               "tags": {"bead:cx-ab1.2": "1"}}),
    ]
}

fn ids(found: &[&Value]) -> Vec<String> {
    found.iter().map(|s| s["sessionId"].as_str().unwrap().to_owned()).collect()
}

#[test]
fn a_link_finds_its_harness_session_on_the_host_it_names_first() {
    let rows = rows();
    let here = link("https://cmux.com/deeplink/agent?harness=claude&session=a1");
    assert_eq!(ids(&by_link(&rows, &here, "big-red").unwrap()), ["m1", "m3"]);
    let on_hb = link("https://cmux.com/deeplink/agent?harness=claude&session=a1&host=hb");
    assert_eq!(ids(&by_link(&rows, &on_hb, "big-red").unwrap()), ["m3", "m1"]);
    // The link's harness must be the session's family, or an older peer's harness.
    let wrong = link("https://cmux.com/deeplink/agent?harness=codex&session=a1");
    assert!(by_link(&rows, &wrong, "big-red").unwrap().is_empty());
    let old = [
        json!({"sessionId": "o1", "agentSessionId": "a7", "name": "x", "harness": "codex"}),
        json!({"sessionId": "o2", "agentSessionId": "a7", "name": "y", "harness": "claude"}),
    ];
    let claude = link("https://cmux.com/deeplink/agent?harness=claude&session=a7");
    assert_eq!(ids(&by_link(&old, &claude, "big-red").unwrap()), ["o2"]);
}

/// A peer's connection reads a card's session text masked, as it reads a summary's.
#[test]
fn a_card_reads_masked_on_a_peers_connection() {
    let token = format!("gh{}_{}", "p", "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS1234");
    let summary = json!({
        "sessionId": "m1", "harness": "claude", "lastSeq": 3, "name": "deploy",
        "title": format!("rotate {token}"), "lastPrompt": format!("push {token}"),
        "lastMessage": {"role": "agent", "text": format!("used {token}")},
        "lastTurn": {"status": "failed", "errorText": format!("bad {token}")},
    });
    let reply = json!({"session": card(&summary, Some("big-red")), "matches": [card(&summary, Some("big-red"))]});
    let msg = crate::rpc::Message::ok(json!(1), reply);
    let Some(crate::rpc::Message::Response { result: Some(masked), .. }) =
        crate::server::peer_text::masked(&msg)
    else {
        panic!("a card with a secret is not masked for a peer");
    };
    assert!(!masked.to_string().contains("ghp_"), "{masked}");
    assert_eq!(masked["session"]["lastMessage"]["text"], "used [GitHub Personal Access Token]");
    assert_eq!(masked["session"]["name"], "deploy");
}

#[test]
fn a_link_to_a_moved_chat_leads_to_where_it_runs_now() {
    // m1 ran on desk-mac and moved to gcp-1, keeping its ids (`transfer_in.rs`).
    let rows = vec![
        json!({"sessionId": "m1", "agentSessionId": "a1", "name": "fix", "family": "codex",
               "harness": "codex", "status": "closed",
               "movedTo": {"host": "gcp-1", "sessionId": "m1", "cwd": "/home/cmux/w"}}),
        json!({"sessionId": "m1", "agentSessionId": "a1", "name": "gcp-1/fix",
               "family": "codex", "harness": "codex", "peer": "gcp-1", "status": "idle"}),
    ];
    let footer = link("https://cmux.com/deeplink/agent?harness=codex&session=a1&host=desk-mac");
    let found = follow_moves(by_link(&rows, &footer, "desk-mac").unwrap(), &rows, "desk-mac");
    assert_eq!(found[0]["peer"], "gcp-1", "the live copy first: {found:?}");
    assert!(found[1]["movedTo"].is_object());
    // By id or name too, and the target joins even when only the moved copy matched.
    let found = follow_moves(by_key(&rows, "desk-mac/fix", "desk-mac"), &rows, "desk-mac");
    assert_eq!(found.len(), 2, "{found:?}");
    assert_eq!(found[0]["peer"], "gcp-1");
    // A target not listed (its peer is gone): the moved copy answers, saying where it went.
    let alone = &rows[..1];
    let found = follow_moves(by_key(alone, "m1", "desk-mac"), alone, "desk-mac");
    assert_eq!(found.len(), 1);
    assert_eq!(card(found[0], Some("desk-mac"))["movedTo"]["host"], "gcp-1");
}

#[test]
fn a_key_finds_by_id_then_host_and_name_then_bare_name() {
    let rows = rows();
    assert_eq!(ids(&by_key(&rows, "hb/m2", "big-red")), ["m2"]);
    assert_eq!(ids(&by_key(&rows, "a2", "big-red")), ["m2"]);
    assert_eq!(ids(&by_key(&rows, "review", "big-red")), ["m1", "m3"]);
    assert_eq!(ids(&by_key(&rows, "big-red/review", "big-red")), ["m1"]);
    assert_eq!(ids(&by_key(&rows, "builder", "big-red")), ["m2"]);
    assert!(by_key(&rows, "nobody", "big-red").is_empty());
}

#[test]
fn locate_prefers_a_closed_exact_name_over_a_live_prefix() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    for (id, name, status) in [("closed", "review", "closed"), ("live", "review-2", "idle")] {
        let meta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": id,
            "name": name,
            "harness": "claude",
            "family": "claude",
            "cwd": "/tmp",
            "status": status,
            "createdAt": 1,
            "updatedAt": 1
        }))
        .unwrap();
        hub.insert_test_session(meta);
    }
    let found = hub.locate("review", false, false).unwrap();
    assert_eq!(found["session"]["sessionId"], "closed");
}

#[test]
fn a_bead_id_finds_the_sessions_that_carry_it() {
    let rows = rows();
    assert_eq!(ids(&by_key(&rows, "cx-ab1.2", "big-red")), ["m3"]);
    assert!(by_key(&rows, "cx-ab1", "big-red").is_empty());
    // A session named like the bead wins a plain lookup, never a bead-only one.
    let mut named = rows.clone();
    named.push(json!({"sessionId": "m4", "name": "cx-ab1.2", "harness": "claude"}));
    assert_eq!(ids(&by_key(&named, "cx-ab1.2", "big-red")), ["m4"]);
    assert_eq!(ids(&by_bead(&named, "cx-ab1.2")), ["m3"]);
    assert_eq!(card(&rows[2], Some("big-red"))["beads"], json!(["cx-ab1.2"]));
    assert_eq!(card(&rows[0], Some("big-red"))["beads"], json!([]));
}

/// A sub-session (`PARENT/SHORT`) is found by its short name, here or on a peer, on a `/`
/// boundary only, and only when no whole name matches.
#[test]
fn a_sub_session_is_found_by_its_short_name() {
    let mut rows = rows();
    rows.push(json!({"sessionId": "m5", "name": "claude-sr2/mac-ci-3", "harness": "claude"}));
    rows.push(json!({"sessionId": "m6", "name": "hb/claude-sr2/mac-ci-4", "peer": "hb",
                     "harness": "claude"}));
    assert_eq!(ids(&by_key(&rows, "mac-ci-3", "mac-a")), ["m5"]);
    assert_eq!(ids(&by_key(&rows, "mac-ci-4", "mac-a")), ["m6"]);
    assert_eq!(ids(&by_key(&rows, "hb/mac-ci-4", "mac-a")), ["m6"]);
    assert_eq!(ids(&by_key(&rows, "mac-a/mac-ci-3", "mac-a")), ["m5"]);
    assert!(by_key(&rows, "ci-3", "mac-a").is_empty());
    rows.push(json!({"sessionId": "m7", "name": "mac-ci-3", "harness": "claude"}));
    assert_eq!(ids(&by_key(&rows, "mac-ci-3", "mac-a")), ["m7"], "a whole name wins");
}

/// Review of #27791: a host-qualified key keeps that host's exact name first, and a short
/// name never crosses to another host.
#[test]
fn a_host_qualified_short_name_stays_on_its_host_after_its_exact_names() {
    let rows = vec![
        json!({"sessionId": "m1", "name": "lane", "harness": "claude"}),
        json!({"sessionId": "m2", "name": "parent/hb/lane", "harness": "claude"}),
        json!({"sessionId": "m3", "name": "cg/parent/hb/x", "peer": "cg", "harness": "claude"}),
        json!({"sessionId": "m4", "name": "a/x", "harness": "claude"}),
    ];
    assert_eq!(ids(&by_key(&rows, "hb/lane", "hb")), ["m1"]);
    assert!(by_key(&rows, "nohost/x", "hb").is_empty());
    assert_eq!(ids(&by_key(&rows, "hb/x", "hb")), ["m4"], "on host hb only, not cg's m3");
    assert_eq!(ids(&by_key(&rows, "x", "hb")), ["m3", "m4"], "a bare one: both, a tie");
    // A prefix still wins, as before short names.
    let mut rows = rows;
    rows.push(json!({"sessionId": "m5", "name": "xy", "harness": "claude"}));
    assert_eq!(ids(&by_key(&rows, "x", "hb")), ["m5"]);
}

#[test]
fn a_card_carries_the_sessions_own_link() {
    let rows = rows();
    let card = card(&rows[2], Some("big-red"));
    assert_eq!(card["host"], "hb");
    assert_eq!(
        card["link"],
        "https://cmux.com/deeplink/agent?harness=claude&session=a1&host=hb&name=review"
    );
    let none = card_without_agent_id();
    assert_eq!(none["link"], Value::Null);
}

fn card_without_agent_id() -> Value {
    card(&json!({"sessionId": "m9", "name": "new one", "harness": "claude"}), Some("big-red"))
}

#[test]
fn owner_selector_bound_is_checked_in_bytes() {
    assert!(validate_owner_query(&"a".repeat(OWNER_QUERY_BYTES)).is_ok());
    let error = validate_owner_query(&"é".repeat(OWNER_QUERY_BYTES / 2 + 1)).unwrap_err();
    assert_eq!(error.code, -32602);
    assert_eq!(error.data.unwrap()["limit"], OWNER_QUERY_BYTES);
}

#[test]
fn owner_reply_bound_reports_ambiguous_instead_of_missing() {
    let error =
        enforce_owner_reply(&json!({"matches": ["x".repeat(OWNER_REPLY_BYTES)]})).unwrap_err();
    assert_eq!(error.code, -32602);
    assert_eq!(error.data.unwrap()["state"], "ambiguous");
}

#[test]
fn exact_owner_reads_one_session_without_building_other_summaries() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    for i in 0..1_000 {
        let meta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA,
            "id": format!("other-{i}"),
            "name": format!("other-{i}"),
            "harness": "claude",
            "family": "claude",
            "cwd": "/tmp",
            "status": "idle",
            "createdAt": i + 1,
            "updatedAt": i + 1
        }))
        .unwrap();
        hub.insert_test_session(meta);
    }
    let target = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": "target",
        "name": "target",
        "harness": "claude",
        "family": "claude",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 2_000,
        "updatedAt": 2_000
    }))
    .unwrap();
    hub.insert_test_session(target);
    let before = hub.summaries_built.load(std::sync::atomic::Ordering::SeqCst);
    let reply = hub.locate_owner("target", false, true, false).unwrap();
    let after = hub.summaries_built.load(std::sync::atomic::Ordering::SeqCst);
    assert_eq!(reply["session"]["sessionId"], "target");
    assert_eq!(after - before, 1, "exact owner lookup built unrelated summaries");
}

/// A chat moved to a hub machine and back keeps its id, and the hub lists the copy it left there
/// until that machine's next heartbeat. Its bare id names the one chat here meanwhile, not two
/// live chats a control command refuses as ambiguous (2026-11-29 00:52Z: every return's purge by
/// id exited 2, `session_ambiguous`); a hub row of another id is still found.
#[test]
fn a_chat_back_from_a_hub_machine_is_the_one_its_id_names_before_that_machine_heartbeats() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    let id = "0198f2a4-0000-7000-8000-0000000000aa";
    let other = "0198f2a4-0000-7000-8000-0000000000bb";
    let meta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA,
        "id": id,
        "name": "offload-probe",
        "harness": "claude",
        "family": "claude",
        "cwd": "/tmp",
        "status": "idle",
        "createdAt": 1,
        "updatedAt": 1
    }))
    .unwrap();
    hub.insert_test_session(meta);
    let row = |session_id: &str, name: &str| crate::mesh::BookSession {
        name: name.into(),
        session_id: session_id.into(),
        host: "machine-b".into(),
        daemon_id: "d-b".into(),
        harness: "claude".into(),
        state: "ready".into(),
        last_seen_at: 5,
        ..Default::default()
    };
    hub.set_mesh_book(
        [("machine-b".to_owned(), 5)].into_iter().collect(),
        vec![row(id, "offload-probe"), row(other, "elsewhere")],
    );

    let reply = hub.locate(id, false, true).expect("resolved");
    let matches = reply["matches"].as_array().expect("matches");
    assert_eq!(matches.len(), 1, "{reply}");
    assert_eq!(matches[0]["sessionId"], id);
    assert!(matches[0]["peer"].is_null(), "the chat here, not the copy it left: {reply}");

    let reply = hub.locate(other, false, true).expect("a hub row of another id");
    assert_eq!(reply["session"]["peer"], "machine-b", "{reply}");
}

/// A hub with `chats` idle chats named `lane-N` (ids `chat-N`, agent sessions `agent-N`), one of
/// them a sub-session `lane-1/ci-3` with a given handle and a bead, and one closed.
fn hub_of(chats: usize) -> Arc<Hub> {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    for index in 0..chats {
        let mut meta = json!({
            "schema": crate::store::META_SCHEMA, "id": format!("chat-{index}"),
            "name": format!("lane-{index}"), "harness": "claude", "family": "claude",
            "agentSessionId": format!("agent-{index}"), "cwd": "/tmp", "status": "idle",
            "createdAt": 1, "updatedAt": 1 + index as u64
        });
        if index == 0 {
            meta["name"] = json!("lane-1/ci-3");
            meta["handle"] = json!("mango");
            meta["tags"] = json!({"bead:cx-ab1.2": {"value": "1"}});
        }
        if index == 1 && chats > 2 {
            meta["status"] = json!("closed");
        }
        hub.insert_test_session(serde_json::from_value(meta).unwrap());
    }
    hub
}

/// Every form a key takes: what a lookup finds among the rows it builds is what it finds among
/// every row, live or closed, so no chat a key named before is now missed.
#[test]
fn a_lookup_finds_among_the_rows_it_builds_what_it_finds_among_every_row() {
    let hub = hub_of(40);
    let keys = [
        "chat-7",
        "chat-1",
        "chat-",
        "chat-3",
        "lane-7",
        "lane-",
        "lane-1/ci-3",
        "ci-3",
        "mango",
        "MANGO",
        "agent-9",
        "local/chat-7",
        "local/lane-7",
        "local/lane-",
        "local/ci-3",
        "local/mango",
        "LOCAL/chat-7",
        "cx-ab1.2",
        "other/chat-7",
        "nobody",
        "7",
        "lane-1",
    ];
    let every = |_: &SessionMeta| true;
    let none = |_: &RemoteSession| false;
    for key in keys {
        let names = Names::new(key, None, false);
        let named = |m: &SessionMeta| names.may_name_here(m, "local");
        for closed in [false, true] {
            let all = hub.located_summaries_for(&none, &every, closed, true);
            let built = hub.located_summaries_for(&none, &named, closed, true);
            assert_eq!(
                ids(&by_key_exact(&built, key, "local")),
                ids(&by_key_exact(&all, key, "local")),
                "{key:?} exactly, closed {closed}"
            );
            assert_eq!(
                ids(&by_key(&built, key, "local")),
                ids(&by_key(&all, key, "local")),
                "{key:?}, closed {closed}"
            );
        }
    }
    // A bead-only lookup and a link's.
    let bead = Names::new("cx-ab1.2", None, true);
    let built = hub.located_summaries_for(&none, &|m| bead.may_name_here(m, "local"), false, true);
    assert_eq!(ids(&by_bead(&built, "cx-ab1.2")), ["chat-0"]);
    let to = link("https://cmux.com/deeplink/agent?harness=claude&session=agent-9");
    let linked = Names::new("x", Some(&to), false);
    let built =
        hub.located_summaries_for(&none, &|m| linked.may_name_here(m, "local"), false, true);
    assert_eq!(ids(&by_link(&built, &to, "local").unwrap()), ["chat-9"]);
}

/// A lifecycle command names one chat (`acpmux send NAME`, `session stop NAME`): its lookup
/// builds that chat's row, beside 2 chats or 200. It built every chat's row before, and with
/// 1,500 chats and 200 of them restarted through the CLI that was 55% of the daemon's CPU.
#[test]
fn a_lookup_of_one_chat_builds_one_row_beside_2_chats_or_200() {
    for chats in [2, 200] {
        let hub = hub_of(chats);
        let none = |_: &RemoteSession| false;
        for key in ["chat-0", "lane-1/ci-3", "mango", "agent-0", "local/chat-0"] {
            let names = Names::new(key, None, false);
            let named = |m: &SessionMeta| names.may_name_here(m, "local");
            let built = hub.located_summaries_for(&none, &named, false, true);
            assert_eq!(built.len(), 1, "{key:?} beside {chats} chats builds one row");
            let found = hub.locate(key, false, false).unwrap();
            assert_eq!(found["session"]["sessionId"], "chat-0", "{key:?} beside {chats} chats");
        }
    }
}
