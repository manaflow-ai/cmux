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

/// A tab row's link names the harness profile (`claude-opus`), not the family.
#[test]
fn workspace_roster_links_minted_under_the_harness_resolve() {
    let rows = vec![json!({"sessionId":"m9","family":"claude","harness":"claude-opus",
        "agentSessionId":"n9"})];
    for text in
        ["cmux://agent/claude-opus/n9", "cmux://agent/claude/n9", "cmux://agent/claude-opus/m9"]
    {
        assert_eq!(ids(&by_link(&rows, &link(text), "local").unwrap()), ["m9"], "{text}");
    }
    assert!(by_link(&rows, &link("cmux://agent/codex/n9"), "local").map_or(true, |f| f.is_empty()));
}

#[test]
fn workspace_roster_reply_links_survive_native_id_assignment() {
    let mut rows = rows();
    let early = link("cmux://agent/claude/m1");
    assert_eq!(ids(&by_link(&rows, &early, "local").unwrap()), ["m1"]);
    rows.push(json!({"sessionId":"hb/m4", "peer":"hb","family":"claude","agentSessionId":"m1"}));
    assert_eq!(ids(&by_link(&rows, &early, "local").unwrap()), ["hb/m4"]);
    let peer = link("cmux://agent/claude/m4");
    assert_eq!(ids(&by_link(&rows, &peer, "local").unwrap()), ["hb/m4"]);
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

/// `reply_to.rs`: a resting session that names an answering session is listed as that session
/// on the same machine; a bare name prefers this machine's live session over peers' namesakes.
#[test]
fn a_resting_tagged_row_answers_as_its_answerer_and_a_bare_name_prefers_a_live_local_one() {
    let rows = vec![
        json!({"sessionId": "a", "name": "boss", "status": "ready"}),
        json!({"sessionId": "b", "name": "turn-1", "status": "idle",
               "tags": {"session.reply_to": "boss"}}),
        json!({"sessionId": "c", "name": "peer-b/boss", "peer": "peer-b", "status": "ready"}),
        json!({"sessionId": "d", "name": "peer-b/turn-9", "peer": "peer-b", "status": "closed",
               "tags": {"session.reply_to": "boss"}}),
        json!({"sessionId": "e", "name": "turn-2", "status": "running",
               "tags": {"session.reply_to": "boss"}}),
        json!({"sessionId": "f", "name": "peer-a/boss", "peer": "peer-a", "status": "ready",
               "stale": true}),
    ];
    let ids = |found: Vec<&Value>| -> Vec<String> {
        found.iter().map(|r| r["sessionId"].as_str().unwrap().to_owned()).collect()
    };
    assert_eq!(ids(answering_rows(&rows, vec![&rows[1]], "this-mac")), ["a"]);
    assert_eq!(ids(answering_rows(&rows, vec![&rows[3]], "this-mac")), ["c"], "same host");
    assert_eq!(ids(answering_rows(&rows, vec![&rows[4]], "this-mac")), ["e"], "running: itself");
    assert_eq!(ids(answering_rows(&rows, vec![&rows[0], &rows[1]], "this-mac")), ["a"]);
    let all = vec![&rows[5], &rows[2], &rows[0]];
    assert_eq!(ids(prefer_live_local(all.clone(), "boss")), ["a"]);
    assert_eq!(ids(prefer_live_local(all.clone(), "peer-b/boss")), ["f", "c", "a"]);
    // None live here: the live peer's, never a stale or unreachable one.
    assert_eq!(ids(prefer_live_local(vec![&rows[5], &rows[2]], "boss")), ["c"]);
    assert_eq!(ids(prefer_live_local(vec![&rows[2], &rows[5]], "boss")), ["c"]);
    // Two live peers' namesakes stay two: the caller names the host.
    let g = json!({"sessionId": "g", "name": "peer-c/boss", "peer": "peer-c", "status": "idle"});
    assert_eq!(ids(prefer_live_local(vec![&rows[2], &g], "boss")), ["c", "g"]);
    // None live anywhere: every match, as before.
    assert_eq!(ids(prefer_live_local(vec![&rows[5], &rows[3]], "boss")), ["f", "d"]);
}

/// `_acpmux/resolve` took 0.36-0.46 s for a live chat's exact name and 1.5-7 s for a name no
/// chat has on Lawrence's Mac (5,034 chats, 2026-12-07): it built every chat's row here before
/// its matchers read four fields of each (the rows of the closed ones too, on a miss), and
/// listed every closed chat's row again for the close names. A peer's row is judged before it
/// is copied (`may_name`); a row here is judged from its record the same way, so a lookup builds
/// only the rows it could name, at 300 chats and at 3,000.
#[test]
fn a_lookup_builds_only_the_rows_it_could_name() {
    let mut times = Vec::new();
    for n in [300_usize, 3_000] {
        let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
        for i in 0..n {
            let mut meta = json!({
                "schema": crate::store::META_SCHEMA,
                "id": format!("id-{i:05}"),
                "name": format!("chat-{i}"),
                "harness": "claude",
                "family": "claude",
                "cwd": "/tmp",
                // One chat in ten is live, as on a Mac that has run a while.
                "status": if i % 10 == 0 { "idle" } else { "closed" },
                "agentSessionId": format!("native-{i}"),
                "createdAt": i + 1,
                "updatedAt": i + 1
            });
            meta["tags"] = json!({ crate::beads::tag_key(&format!("cx-b{i}")): {"value": "1"} });
            hub.insert_test_session(serde_json::from_value(meta).unwrap());
        }
        let solo = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "zz-unique-0001", "name": "team/solo-lane",
            "harness": "claude", "family": "claude", "cwd": "/tmp", "status": "closed",
            "createdAt": 1, "updatedAt": 1
        }))
        .unwrap();
        hub.insert_test_session(solo);
        let lonely = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "yy-other-0001", "name": "lonely-name",
            "harness": "claude", "family": "claude", "cwd": "/tmp", "status": "idle",
            "createdAt": 1, "updatedAt": 1
        }))
        .unwrap();
        hub.insert_test_session(lonely);
        let built = || LOCATED_OWN_ROWS.with(|c| c.get());
        let mut look = |query: &str| {
            let before = built();
            let start = std::time::Instant::now();
            let reply = hub.locate(query, false, true);
            times.push((n, query.to_owned(), start.elapsed().as_secs_f64() * 1000.0));
            (reply, built() - before)
        };
        // A live chat's exact name, a closed chat's, its id, its native id and a miss.
        let (reply, rows) = look("chat-250");
        assert_eq!(reply.unwrap()["session"]["sessionId"], "id-00250");
        assert!(rows <= 12, "{n} chats: a live name built {rows} rows");
        let (reply, rows) = look("chat-251");
        assert_eq!(reply.unwrap()["session"]["sessionId"], "id-00251");
        assert!(rows <= 12, "{n} chats: a closed name built {rows} rows");
        let (reply, rows) = look("id-00251");
        assert_eq!(reply.unwrap()["session"]["name"], "chat-251");
        assert!(rows <= 2, "{n} chats: an id built {rows} rows");
        let (reply, rows) = look("native-251");
        assert_eq!(reply.unwrap()["session"]["sessionId"], "id-00251");
        assert!(rows <= 2, "{n} chats: a native id built {rows} rows");
        let (reply, rows) = look("cx-b251");
        assert_eq!(reply.unwrap()["session"]["sessionId"], "id-00251");
        assert!(rows <= 2, "{n} chats: a bead built {rows} rows");
        let (reply, rows) = look("nobody-here");
        assert!(reply.is_err());
        assert_eq!(rows, 0, "{n} chats: a miss built {rows} rows");
        // An id's prefix, a whole name, a short name and a name's prefix still find theirs.
        for (query, id) in [
            ("zz-uniq", "zz-unique-0001"),
            ("team/solo-lane", "zz-unique-0001"),
            ("solo-lane", "zz-unique-0001"),
            ("lonely-n", "yy-other-0001"),
        ] {
            let (reply, rows) = look(query);
            assert_eq!(reply.unwrap()["session"]["sessionId"], id, "{query}");
            assert!(rows <= 4, "{n} chats: {query} built {rows} rows");
        }
    }
    println!("PERF resolve {times:?} (chats, query, ms)");
}

fn stand_in<'a>(
    rows: &'a [Value],
    found: &[&'a Value],
    query: &str,
    alias: Option<&str>,
) -> Option<&'a str> {
    standing_in(rows, found, query, "cg", alias).and_then(|r| r["sessionId"].as_str())
}

/// `standing_in`: a name whose own session is closed answers through the newest live session on
/// its host tagged `session.reply_to` with it, before peers' namesakes; old names through the
/// table's target (Leo: "chiefs need to be aliased/aliasable and messageable").
#[test]
fn a_closed_answerer_name_reaches_its_newest_live_turn_on_its_host() {
    let rows = vec![
        json!({"sessionId": "01a1", "name": "chief", "status": "closed"}),
        json!({"sessionId": "01a2", "name": "optchat-1", "status": "waiting",
               "tags": {"session.reply_to": "chief"}}),
        json!({"sessionId": "01a3", "name": "optchat-2", "status": "running",
               "tags": {"session.reply_to": "chief"}}),
        json!({"sessionId": "01a4", "name": "peer-b/chief", "peer": "peer-b", "status": "ready"}),
        json!({"sessionId": "01a5", "name": "peer-b/turn-1", "peer": "peer-b", "status": "ready",
               "tags": {"session.reply_to": "boss"}}),
        json!({"sessionId": "01a9", "name": "optchat-9", "status": "closed",
               "tags": {"session.reply_to": "chief"}}),
        json!({"sessionId": "01a8", "name": "peer-c/turn-8", "peer": "peer-c", "status": "ready",
               "peerState": "offline", "tags": {"session.reply_to": "boss"}}),
    ];
    // Bare, host-qualified, and an old name the table maps: this host's newest live turn.
    assert_eq!(stand_in(&rows, &[&rows[0], &rows[3]], "chief", None), Some("01a3"));
    assert_eq!(stand_in(&rows, &[&rows[0]], "cg/chief", None), Some("01a3"));
    assert_eq!(stand_in(&rows, &[], "optchat-old", Some("chief")), Some("01a3"));
    // A peer's own live session answers for its host; a peer without one: its live turn.
    assert_eq!(stand_in(&rows, &[&rows[3]], "peer-b/chief", None), None);
    assert_eq!(stand_in(&rows, &[], "peer-b/boss", None), Some("01a5"));
    assert_eq!(stand_in(&rows, &[], "peer-c/boss", None), None);
    // A live session here with the name answers itself; an untagged name has no stand-in.
    let live = json!({"sessionId": "01a6", "name": "chief", "status": "ready"});
    assert_eq!(stand_in(&rows, &[&live, &rows[3]], "chief", None), None);
    assert_eq!(stand_in(&rows, &[], "nobody", None), None);
}

/// The Chief app runs each turn in a session tagged `session.reply_to=chief` and leaves it
/// resting; this machine's own `chief` session is closed. `chief` was refused as ambiguous
/// between peers' Chiefs, and an old turn name the seed maps to `chief` was no session, because
/// the lookup never built the resting turn's row (`may_name_own` read names only) (2026-12-11).
#[test]
fn a_name_whose_session_is_closed_reaches_its_resting_tagged_turn_here() {
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("reply-to.seed.json"), r#"{"optchat-6b68ac4a-*": "chief"}"#)
        .unwrap();
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    *hub.reply_to.lock().unwrap() = crate::reply_to::Table::at(Some(dir.path().to_path_buf()));
    let add = |id: &str, name: &str, status: &str, reply_to: Option<&str>| {
        let mut meta = json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": name, "harness": "claude",
            "family": "claude", "cwd": "/tmp", "status": status, "createdAt": 1, "updatedAt": 1
        });
        if let Some(target) = reply_to {
            meta["tags"] = json!({ crate::reply_to::TAG: {"value": target} });
        }
        hub.insert_test_session(serde_json::from_value(meta).unwrap());
    };
    add("01-chief", "chief", "closed", None);
    add("02-turn", "optchat-6b68ac4a-3000", "closed", Some("chief"));
    add("03-turn", "optchat-6b68ac4a-3272", "idle", Some("chief"));
    add("04-other", "notes", "idle", None);
    let own = crate::pairing::machine_name();
    let id = |query: &str| {
        hub.locate(query, false, true)
            .map(|r| r["session"]["sessionId"].as_str().unwrap_or_default().to_owned())
            .unwrap_or_else(|e| format!("error: {}", e.message))
    };
    assert_eq!(id("chief"), "03-turn", "a bare name");
    assert_eq!(id(&format!("{own}/chief")), "03-turn", "this host's name");
    assert_eq!(id("optchat-6b68ac4a-1876"), "03-turn", "an old turn name, by the seed");
    assert!(id("optchat-7777").starts_with("error"), "a name nothing answers for");
    add("05-boss", "boss", "idle", None);
    add("06-turn", "boss-turn-9", "idle", Some("boss"));
    assert_eq!(id("boss"), "05-boss", "a live session of that name answers itself");
}
