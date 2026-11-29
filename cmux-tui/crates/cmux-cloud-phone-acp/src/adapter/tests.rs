use super::*;

fn adapter() -> Adapter {
    Adapter::new("vm_owner".into(), "team_owner".into())
}
fn phone(a: &mut Adapter, id: u64, method: &str, params: Value) -> Effects {
    a.phone(json!({"jsonrpc":"2.0","id":id,"method":method,"params":params})).unwrap()
}
fn respond(a: &mut Adapter, command: &Value, data: Value) -> Effects {
    a.native(json!({"id":command["id"],"ok":true,"data":data})).unwrap()
}
fn directory(a: &mut Adapter) {
    let asked = phone(a, 1, "_acpmux/watch", json!({"enabled":true}));
    assert_eq!(asked.to_native[0]["cmd"], "list-workspaces");
    let out = respond(
        a,
        &asked.to_native[0],
        json!({"workspaces":[{"screens":[{"panes":[{"tabs":[
            {"surface":7,"name":"Cloud chat","conversation":{"agent_session":{"session":"sess_a","harness":"claude"}}},
            {"surface":99,"kind":"pty","name":"not a chat"}
        ]}]}]}]}),
    );
    assert_eq!(out.to_phone[0]["result"]["sessions"].as_array().unwrap().len(), 1);
    assert_eq!(out.to_phone[0]["result"]["sessions"][0]["sessionId"], "sess_a");
}

#[test]
fn native_history_and_live_records_keep_their_actual_sequence_and_shape() {
    let mut a = adapter();
    directory(&mut a);
    let asked = phone(
        &mut a,
        2,
        "_acpmux/attach",
        json!({"sessionId":"sess_a","afterSeq":41,"limit":50,"kinds":["transcript"],"eventStream":true}),
    );
    assert_eq!(asked.to_native[0]["cmd"], "agent-session-attach");
    assert_eq!(asked.to_native[0]["surface"], 7);
    assert_eq!(asked.to_native[0]["after_seq"], 41);
    assert!(asked.to_native[0].get("sessionId").is_none());
    let record = json!({"sessionId":"sess_a","seq":57,"at":1234,"dir":"in","kind":"session.update",
        "msg":{"method":"session/update","params":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"actual answer"}}}}});
    let page = json!({"session":{"sessionId":"sess_a","name":"Cloud chat"},"events":[record],"hasMore":true});
    let reply = respond(&mut a, &asked.to_native[0], page.clone());
    assert_eq!(reply.to_phone[0]["result"], page);
    let live =
        a.native(json!({"event":"agent-session-record","surface":7,"record":record})).unwrap();
    assert_eq!(live.to_phone[0]["params"], record);
    assert_eq!(live.to_phone[0]["method"], "_acpmux/event");
    let other = a.native(json!({"event":"agent-session-record","surface":7,"record":{"sessionId":"sess_other","seq":58}})).unwrap();
    assert!(other.to_phone.is_empty());
}

#[test]
fn prompt_attaches_then_answers_at_durable_acceptance_without_waiting_for_turn_end() {
    let mut a = adapter();
    directory(&mut a);
    let params = json!({"sessionId":"sess_a","prompt":[{"type":"text","text":"one"},{"type":"text","text":" two"}],
        "_meta":{"acpmux":{"promptId":"phone-unique-1","steer":false}}});
    let asked = phone(&mut a, 2, "session/prompt", params);
    assert_eq!(asked.to_native[0]["cmd"], "agent-session-attach");
    let ready = respond(
        &mut a,
        &asked.to_native[0],
        json!({"session":{"sessionId":"sess_a","harness":"claude","currentModeId":"default",
            "enforcement":{"policy":"ask"}},"events":[]}),
    );
    assert!(ready.to_phone.is_empty());
    assert_eq!(ready.to_native[0]["cmd"], "agent-session-prompt");
    assert_eq!(ready.to_native[0]["text"], "one two");
    assert_eq!(ready.to_native[0]["prompt_id"], "phone-unique-1");
    let accepted = respond(
        &mut a,
        &ready.to_native[0],
        json!({"prompt_id":"phone-unique-1","turn_id":"turn-9","queued":false}),
    );
    assert_eq!(accepted.to_phone[0]["method"], "_acpmux/prompt_accepted");
    assert_eq!(accepted.to_phone[1]["id"], 2);
    assert_eq!(accepted.to_phone[1]["result"], json!({}));
}

/// The phone's Send and Return ask to steer a running turn. A Cloud chat can't steer, so the
/// prompt runs after the turn, as acpmux runs one an agent can't steer; only a prompt that
/// must steer or not run (`steerOnly`) is refused, and nothing typed is lost.
#[test]
fn a_steer_runs_after_the_turn_and_only_a_steer_only_prompt_is_refused() {
    let mut a = adapter();
    directory(&mut a);
    let params = json!({"sessionId":"sess_a","prompt":[{"type":"text","text":"go"}],
        "_meta":{"acpmux":{"promptId":"phone-steer-1","steer":true}}});
    let asked = phone(&mut a, 2, "session/prompt", params);
    assert!(asked.to_phone.is_empty(), "a steer was refused: {:?}", asked.to_phone);
    assert_eq!(asked.to_native[0]["cmd"], "agent-session-attach");
    let ready = respond(
        &mut a,
        &asked.to_native[0],
        json!({"session":{"sessionId":"sess_a","harness":"claude","currentModeId":"default",
            "enforcement":{"policy":"ask"}},"events":[]}),
    );
    assert_eq!(ready.to_native[0]["cmd"], "agent-session-prompt");
    assert_eq!(ready.to_native[0]["prompt_id"], "phone-steer-1");

    let only = json!({"sessionId":"sess_a","prompt":[{"type":"text","text":"now"}],
        "_meta":{"acpmux":{"promptId":"phone-steer-2","steer":true,"steerOnly":true}}});
    let refused = phone(&mut a, 3, "session/prompt", only);
    assert!(refused.to_native.is_empty());
    assert_eq!(refused.to_phone[0]["error"]["code"], -32602);
}

#[test]
fn every_prompt_rechecks_mode_and_refuses_full_access_unknown_or_auto_approved_sessions() {
    for (family, mode, policy, allowed) in [
        ("claude", "default", "ask", true),
        ("claude", "plan", "ask", true),
        ("codex", "ask", "ask", true),
        ("claude", "bypassPermissions", "ask", false),
        ("claude", "acceptEdits", "ask", false),
        ("codex", "agent-full-access", "ask", false),
        ("codex", "agent", "ask", false),
        ("codex", "read-only", "ask", false),
        ("unknown", "default", "ask", false),
        ("claude", "default", "allow", false),
        ("claude", "", "ask", false),
    ] {
        let mut a = adapter();
        directory(&mut a);
        let attach = phone(&mut a, 2, "_acpmux/attach", json!({"sessionId":"sess_a"}));
        respond(
            &mut a,
            &attach.to_native[0],
            json!({"session":{"sessionId":"sess_a",
            "harness":"claude","currentModeId":"default","enforcement":{"policy":"ask"}}}),
        );
        let asked = phone(
            &mut a,
            3,
            "session/prompt",
            json!({"sessionId":"sess_a",
            "prompt":[{"type":"text","text":"hello"}],"_meta":{"acpmux":{"promptId":"stable"}}}),
        );
        assert_eq!(asked.to_native[0]["cmd"], "agent-session-attach");
        let result = respond(
            &mut a,
            &asked.to_native[0],
            json!({"session":{"sessionId":"sess_a",
            "family":family,"currentModeId":mode,"enforcement":{"policy":policy}}}),
        );
        assert_eq!(!result.to_native.is_empty(), allowed, "{family}/{mode}/{policy}");
        if !allowed {
            assert!(result.to_phone[0].get("error").is_some());
        }
    }
    assert!(!phone_prompt_mode(&json!({})));
    assert!(!phone_prompt_mode(&json!({"harness":"claude","currentModeId":"default"})));
}

#[test]
fn cannot_route_unknown_session_or_native_commands_or_unsigned_approvals() {
    let mut a = adapter();
    directory(&mut a);
    // An unknown session reads the directory once more, then is refused.
    let asked = phone(&mut a, 2, "_acpmux/attach", json!({"sessionId":"other","surface":7}));
    assert_eq!(asked.to_native[0]["cmd"], "list-workspaces");
    let reply = respond(
        &mut a,
        &asked.to_native[0],
        json!({"workspaces":[{"screens":[{"panes":[{"tabs":[
            {"surface":7,"name":"Cloud chat","conversation":{"agent_session":{"session":"sess_a","harness":"claude"}}}
        ]}]}]}]}),
    );
    assert!(reply.to_native.is_empty());
    assert_eq!(reply.to_phone.len(), 1);
    assert!(reply.to_phone[0].get("error").is_some());
    for (method, params) in [
        ("agent-session-trust", json!({"surface":7})),
        ("_acpmux/permission_respond", json!({"sessionId":"sess_a","optionId":"allow"})),
        ("session/prompt", json!({"sessionId":"sess_a","prompt":[{"type":"text","text":"hello"}]})),
    ] {
        let reply = phone(&mut a, 2, method, params);
        assert!(reply.to_native.is_empty());
        assert!(reply.to_phone[0].get("error").is_some());
        assert!(reply.to_phone[0].get("result").is_none());
    }
}

#[test]
fn a_chat_started_since_the_last_directory_is_found_without_the_phone_reconnecting() {
    let mut a = adapter();
    directory(&mut a);
    let asked = phone(&mut a, 3, "_acpmux/attach", json!({"sessionId":"sess_new"}));
    assert_eq!(asked.to_native[0]["cmd"], "list-workspaces");
    assert!(asked.to_phone.is_empty());
    let replay = respond(
        &mut a,
        &asked.to_native[0],
        json!({"workspaces":[{"screens":[{"panes":[{"tabs":[
            {"surface":7,"name":"Cloud chat","conversation":{"agent_session":{"session":"sess_a","harness":"claude"}}},
            {"surface":8,"name":"New chat","conversation":{"agent_session":{"session":"sess_new","harness":"claude"}}}
        ]}]}]}]}),
    );
    assert!(replay.to_phone.is_empty());
    assert_eq!(replay.to_native.len(), 1);
    assert_ne!(replay.to_native[0]["cmd"], "list-workspaces");
    assert_eq!(replay.to_native[0]["surface"], 8);
}

#[test]
fn page_cursors_are_not_renumbered_and_rebound_tabs_cannot_prompt_another_chat() {
    let mut a = adapter();
    directory(&mut a);
    let request =
        phone(&mut a, 2, "_acpmux/events", json!({"sessionId":"sess_a","beforeSeq":818,"limit":9}));
    let ready = respond(
        &mut a,
        &request.to_native[0],
        json!({"session":{"sessionId":"sess_a"},"events":[]}),
    );
    assert_eq!(ready.to_native[0]["cmd"], "agent-session-events");
    assert_eq!(ready.to_native[0]["before_seq"], 818);
    let result =
        respond(&mut a, &ready.to_native[0], json!({"events":[{"seq":801}],"hasMore":true}));
    assert_eq!(result.to_phone[0]["result"]["events"][0]["seq"], 801);
    let mut other = adapter();
    directory(&mut other);
    let request = phone(
        &mut other,
        2,
        "session/prompt",
        json!({"sessionId":"sess_a","prompt":[{"type":"text","text":"hello"}],"_meta":{"acpmux":{"promptId":"stable"}}}),
    );
    let rejected =
        respond(&mut other, &request.to_native[0], json!({"session":{"sessionId":"different"}}));
    assert!(rejected.to_native.is_empty());
    assert!(rejected.to_phone[0].get("error").is_some());
}

#[test]
fn directory_refresh_detaches_stale_surfaces_and_refuses_inflight_old_pages() {
    let mut a = adapter();
    directory(&mut a);
    let attach = phone(&mut a, 2, "_acpmux/attach", json!({"sessionId":"sess_a"}));
    respond(&mut a, &attach.to_native[0], json!({"session":{"sessionId":"sess_a"}}));
    let stale = phone(&mut a, 3, "_acpmux/attach", json!({"sessionId":"sess_a"}));
    let refresh = phone(&mut a, 4, "_acpmux/sessions", json!({}));
    let removed = respond(&mut a, &refresh.to_native[0], json!({"workspaces":[]}));
    assert_eq!(removed.to_native, vec![json!({"cmd":"agent-session-detach","surface":7})]);
    assert!(!a.attached.contains(&7));
    let late = respond(&mut a, &stale.to_native[0], json!({"session":{"sessionId":"sess_a"}}));
    assert!(late.to_phone[0].get("error").is_some());
    assert!(!a.attached.contains(&7));
    let event = a
        .native(
            json!({"event":"agent-session-record","surface":7,"record":{"sessionId":"sess_a","seq":58}}),
        )
        .unwrap();
    assert!(event.to_phone.is_empty());
}

#[test]
fn pending_requests_are_bounded_expire_and_ignore_late_replies() {
    let mut a = adapter();
    let first = phone(&mut a, 0, "_acpmux/sessions", json!({}));
    for id in 1..MAX_PENDING as u64 {
        assert_eq!(phone(&mut a, id, "_acpmux/sessions", json!({})).to_native.len(), 1);
    }
    assert!(phone(&mut a, 99, "_acpmux/sessions", json!({})).to_native.is_empty());
    for p in a.pending.values_mut() {
        p.deadline = IdleDeadline::new_at(Instant::now() - DEADLINE, DEADLINE, None);
    }
    assert_eq!(a.expire().to_phone.len(), MAX_PENDING);
    assert!(respond(&mut a, &first.to_native[0], json!({"workspaces":[]})).to_phone.is_empty());
    assert_eq!(phone(&mut a, 100, "_acpmux/sessions", json!({})).to_native.len(), 1);
}

fn refuse(a: &mut Adapter, command: &Value, message: &str) -> Effects {
    a.native(json!({"id":command["id"],"ok":false,"error":message})).unwrap()
}

/// `session/new` in a machine that has workspaces: the tab goes in the active ordinary one.
fn start_chat(a: &mut Adapter, id: u64) -> Value {
    let tree = phone(
        a,
        id,
        "session/new",
        json!({"cwd":"/","mcpServers":[],
        "_meta":{"acpmux":{"harness":"claude","policy":"ask"}}}),
    );
    assert_eq!(tree.to_native[0]["cmd"], "list-workspaces");
    let tab = respond(
        a,
        &tree.to_native[0],
        json!({"registry_id":"reg-1","workspaces":[
        {"id":1,"kind":"home","active":false,"screens":[]},
        {"id":3,"kind":"app","active":false,"screens":[]},
        {"id":4,"kind":"normal","active":false,"screens":[]},
        {"id":5,"kind":"normal","active":true,"screens":[]}]}),
    );
    assert_eq!(tab.to_native[0]["cmd"], "new-conversation-tab");
    assert_eq!(tab.to_native[0]["workspace"], 5);
    assert_eq!(
        tab.to_native[0]["agent_session"],
        json!({"host":"registry:reg-1","harness":"claude"})
    );
    let start = respond(a, &tab.to_native[0], json!({"surface":31}));
    start.to_native[0].clone()
}

#[test]
fn a_phone_starts_a_claude_chat_in_the_machine_store_and_can_prompt_it() {
    let mut a = adapter();
    let start = start_chat(&mut a, 2);
    // No folder, model, policy or MCP server from the phone: the machine picks the folder and
    // starts with policy `ask`.
    assert_eq!(
        start,
        json!({"cmd":"agent-session-start","id":start["id"],"surface":31,
        "harness":"claude","vm_kind":"owner"})
    );
    assert_eq!(a.pending.values().next().unwrap().deadline.idle(), START_DEADLINE);
    let started =
        respond(&mut a, &start, json!({"surface":31,"session":"sess_new","conversation":"conv_1"}));
    assert_eq!(started.to_phone[0]["method"], "_acpmux/session_changed");
    assert_eq!(started.to_phone[0]["params"]["session"]["sessionId"], "sess_new");
    assert_eq!(
        started.to_phone[1],
        json!({"jsonrpc":"2.0","id":2,"result":{"sessionId":"sess_new"}})
    );
    // The new chat is in the directory before the next refresh, so the phone prompts it at once.
    let asked = phone(
        &mut a,
        3,
        "session/prompt",
        json!({"sessionId":"sess_new",
        "prompt":[{"type":"text","text":"hi"}],"_meta":{"acpmux":{"promptId":"p-1"}}}),
    );
    assert_eq!(asked.to_native[0]["cmd"], "agent-session-attach");
    assert_eq!(asked.to_native[0]["surface"], 31);
}

#[test]
fn a_prompt_waits_past_the_machines_acceptance_bound() {
    // HQ run 42617701877: a just-started chat's first prompt was accepted after more than 5 s;
    // the machine now waits up to 30 s, and the phone must not give up first.
    let mut a = adapter();
    let start = start_chat(&mut a, 2);
    let _ =
        respond(&mut a, &start, json!({"surface":31,"session":"sess_new","conversation":"conv_1"}));
    let asked = phone(
        &mut a,
        3,
        "session/prompt",
        json!({"sessionId":"sess_new",
        "prompt":[{"type":"text","text":"hi"}],"_meta":{"acpmux":{"promptId":"p-1"}}}),
    );
    assert_eq!(
        a.pending.values().next().unwrap().deadline.idle(),
        DEADLINE,
        "the attach before it"
    );
    let prompt = respond(
        &mut a,
        &asked.to_native[0],
        json!({"session":{"sessionId":"sess_new","family":"claude","currentModeId":"default",
                          "enforcement":{"policy":"ask"}},"events":[],"hasMore":false}),
    );
    assert_eq!(prompt.to_native[0]["cmd"], "agent-session-prompt", "{:?}", prompt.to_native);
    assert_eq!(a.pending.values().next().unwrap().deadline.idle(), PROMPT_DEADLINE);
    assert!(PROMPT_DEADLINE > Duration::from_secs(30));
}

/// A prompt sent and a chat on its tab: the prompt's pending call and when it was made.
fn prompt_pending(a: &mut Adapter) -> (Value, Instant) {
    let start = start_chat(a, 2);
    let _ = respond(a, &start, json!({"surface":31,"session":"sess_new","conversation":"conv_1"}));
    let asked = phone(
        a,
        3,
        "session/prompt",
        json!({"sessionId":"sess_new",
        "prompt":[{"type":"text","text":"hi"}],"_meta":{"acpmux":{"promptId":"p-1"}}}),
    );
    let at = Instant::now();
    let prompt = a
        .native_at(
            at,
            json!({"id":asked.to_native[0]["id"],"ok":true,"data":{"session":{"sessionId":"sess_new",
                "family":"claude","currentModeId":"default","enforcement":{"policy":"ask"}},
                "events":[],"hasMore":false}}),
        )
        .unwrap();
    assert_eq!(prompt.to_native[0]["cmd"], "agent-session-prompt", "{:?}", prompt.to_native);
    (prompt.to_native[0].clone(), at)
}

#[test]
fn a_prompt_whose_chat_keeps_streaming_is_never_timed_out() {
    // Leo, 2026-11-24: "if it's making good progress, it shiukd be allowed to keep going?"
    // An update every 20 s for 2 minutes, against a 35 s bound that used to count from the
    // call: the prompt is still waiting, then answered.
    let mut a = adapter();
    let (prompt, at) = prompt_pending(&mut a);
    let step = Duration::from_secs(20);
    for beat in 1..=6u32 {
        let now = at + step * beat;
        let record = json!({"event":"agent-session-record","surface":31,
            "record":{"sessionId":"sess_new","seq":beat}});
        let streamed = a.native_at(now, record).unwrap();
        assert_eq!(streamed.to_phone[0]["method"], "_acpmux/event");
        let expired = a.expire_at(now + PROMPT_DEADLINE - Duration::from_secs(1));
        assert!(expired.to_phone.is_empty(), "beat {beat}: {:?}", expired.to_phone);
    }
    let now = at + step * 6 + Duration::from_secs(5);
    let accepted = a
        .native_at(
            now,
            json!({"id":prompt["id"],"ok":true,"data":{"prompt_id":"p-1","turn_id":"t-1"}}),
        )
        .unwrap();
    assert_eq!(accepted.to_phone[0]["method"], "_acpmux/prompt_accepted");
    assert_eq!(accepted.to_phone[1], json!({"jsonrpc":"2.0","id":3,"result":{}}));
}

#[test]
fn a_silent_prompt_still_times_out_at_its_silence_bound() {
    let mut a = adapter();
    let (_prompt, at) = prompt_pending(&mut a);
    // An update on another tab is not this prompt's progress.
    let _ = a.native_at(
        at + Duration::from_secs(20),
        json!({"event":"agent-session-record","surface":99,"record":{"sessionId":"sess_x","seq":1}}),
    );
    assert!(a.expire_at(at + PROMPT_DEADLINE - Duration::from_secs(1)).to_phone.is_empty());
    let expired = a.expire_at(at + PROMPT_DEADLINE);
    assert_eq!(expired.to_phone[0]["error"]["message"], "Cloud chat request timed out");
    assert!(a.pending.is_empty());
}

#[test]
fn a_prompt_that_streamed_then_went_silent_times_out_one_bound_after_its_last_update() {
    let mut a = adapter();
    let (_prompt, at) = prompt_pending(&mut a);
    let last = at + Duration::from_secs(100);
    let _ = a.native_at(
        last,
        json!({"event":"agent-session-record","surface":31,"record":{"sessionId":"sess_new","seq":1}}),
    );
    assert!(a.expire_at(last + PROMPT_DEADLINE - Duration::from_secs(1)).to_phone.is_empty());
    assert_eq!(a.expire_at(last + PROMPT_DEADLINE).to_phone.len(), 1);
}

#[test]
fn a_machine_with_no_ordinary_workspace_gets_one_for_the_chat() {
    let mut a = adapter();
    let tree = phone(&mut a, 2, "session/new", json!({}));
    let made = respond(
        &mut a,
        &tree.to_native[0],
        json!({"registry_id":"reg-1","workspaces":[{"id":1,"kind":"home","active":true}]}),
    );
    assert_eq!(made.to_native[0]["cmd"], "create-workspace");
    let tab = respond(&mut a, &made.to_native[0], json!({"workspace":9,"key":"k"}));
    assert_eq!(tab.to_native[0]["cmd"], "new-conversation-tab");
    assert_eq!(tab.to_native[0]["workspace"], 9);
}

#[test]
fn a_refused_start_closes_its_empty_tab_and_tells_the_phone() {
    let mut a = adapter();
    let start = start_chat(&mut a, 2);
    let refused = refuse(&mut a, &start, "agent_session.acpmux_unavailable");
    assert_eq!(refused.to_phone[0]["id"], 2);
    assert_eq!(refused.to_phone[0]["error"]["message"], "agent_session.acpmux_unavailable");
    assert_eq!(refused.to_native, vec![json!({"cmd":"close-surface","surface":31})]);
    assert!(a.surface_sessions.is_empty());
}

#[test]
fn a_phone_start_names_no_other_agent_policy_server_or_option() {
    let mut a = adapter();
    for params in [
        json!({"_meta":{"acpmux":{"harness":"codex"}}}),
        json!({"_meta":{"acpmux":{"policy":"auto"}}}),
        json!({"mcpServers":[{"name":"x","command":"sh"}]}),
        json!({"mcpServers":"sh"}),
        json!({"model":"opus"}),
        json!({"_meta":{"acpmux":{"harness":"claude","model":"opus"}}}),
        json!({"_meta":{"acpmux":{"mode":"bypassPermissions"}}}),
        json!({"_meta":{"acpmux":{"harness":7}}}),
        json!({"_meta":{"acpmux":"claude"}}),
        json!({"_meta":{"other":{}}}),
    ] {
        let out = phone(&mut a, 2, "session/new", params.clone());
        assert!(out.to_native.is_empty(), "{params}");
        assert_eq!(out.to_phone[0]["error"]["code"], -32602, "{params}");
    }
}

#[test]
fn a_start_that_times_out_closes_its_empty_tab() {
    let mut a = adapter();
    start_chat(&mut a, 2);
    for p in a.pending.values_mut() {
        p.deadline = IdleDeadline::new_at(Instant::now() - START_DEADLINE, START_DEADLINE, None);
    }
    let out = a.expire();
    assert_eq!(out.to_phone[0]["id"], 2);
    assert_eq!(out.to_native, vec![json!({"cmd":"close-surface","surface":31})]);
}

#[test]
fn a_start_past_the_session_cap_closes_its_tab_instead_of_listing_it() {
    let mut a = adapter();
    let start = start_chat(&mut a, 2);
    for n in 0..MAX_SESSIONS {
        a.tabs.insert(format!("s-{n}"), Tab { surface: 1000 + n as u64, summary: json!({}) });
    }
    let out = respond(&mut a, &start, json!({"session":"new-chat"}));
    assert_eq!(out.to_phone[0]["id"], 2);
    assert_eq!(out.to_phone[0]["error"]["message"], "Cloud machine has too many chats");
    assert_eq!(out.to_native, vec![json!({"cmd":"close-surface","surface":31})]);
    assert_eq!(a.tabs.len(), MAX_SESSIONS);
    assert!(!a.surface_sessions.contains_key(&31));
}

#[test]
fn a_phone_that_leaves_mid_start_closes_its_empty_tab() {
    let mut a = adapter();
    start_chat(&mut a, 2);
    let out = a.abandon();
    assert!(out.to_phone.is_empty());
    assert_eq!(out.to_native, vec![json!({"cmd":"close-surface","surface":31})]);
    assert!(a.pending.is_empty());
    // Nothing else was waiting: nothing to close.
    assert!(a.abandon().to_native.is_empty());
}
