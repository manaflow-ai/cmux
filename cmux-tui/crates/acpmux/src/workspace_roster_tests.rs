use super::*;
use serde_json::json;

const A: &str = "ws_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const B: &str = "ws_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const TAB: &str = "tab_cccccccccccccccccccccccccccccccc";
const OLD: &str = "tab_dddddddddddddddddddddddddddddddd";

fn chat(session: &str, state: &str) -> Session {
    Session {
        session: session.into(),
        name: Some(session.into()),
        harness: Some("agent-a".into()),
        family: Some("claude".into()),
        state: state.into(),
        workspace_id: Some(A.into()),
        ..Session::default()
    }
}

fn conversation() -> Value {
    json!({
        "id": TAB, "pane_id":"pane_x", "content_kind":"conversation", "name": "Example",
        "extra":{"conversation":{"agent_session":{
            "session":"mux", "harness":"agent-a", "host":"install:mac-a", "host_name":"mac"
        }}}
    })
}

#[test]
fn app_binding_is_enriched_and_agent_link_uses_the_harness_identity() {
    let mut known = chat("mux", "running");
    known.agent_session_id = Some("agent-id".into());
    known.title = Some("Review".into());
    let rows = join(A, None, &[conversation()], &[known]);
    assert_eq!(
        serde_json::to_value(rows).unwrap(),
        json!([{
            "session":"mux", "name":"mux", "title":"Review", "harness":"agent-a",
            "host":"install:mac-a", "host_name":"mac", "state":"live", "tab_id":TAB,
            "pane_id":"pane_x", "agent_link":"cmux://agent/claude/agent-id",
            "tab_link":format!("cmux://tab/{TAB}"), "source":"tab"
        }])
    );
}

#[test]
fn snapshot_binding_survives_a_missing_peer() {
    let rows = join(A, None, &[conversation()], &[]);
    let [row] = rows.as_slice() else { panic!("missing app session") };
    assert_eq!(row.session.as_deref(), Some("mux"));
    assert_eq!(row.name.as_deref(), Some("Example"));
    assert_eq!(row.state, "unknown");
    assert_eq!(row.agent_link.as_deref(), Some("cmux://agent/agent-a/mux"));
}

#[test]
fn moving_to_a_different_tab_and_workspace_overrides_original_env() {
    let mut known = chat("mux", "idle");
    known.tab_id = Some(OLD.into());
    known.agent_session_id = Some("agent-id".into());
    let sessions = [known];
    let tabs = [
        json!({"id":OLD, "content_kind":"terminal", "workspace_id":A}),
        json!({"id":TAB, "content_kind":"conversation", "workspace_id":B,
            "agent":{"session":"acp:agent-id", "bound":true, "harness":"agent-a"}}),
    ];
    assert!(join(A, None, &tabs, &sessions).is_empty());
    let rows = join(B, None, &tabs, &sessions);
    let [row] = rows.as_slice() else { panic!("missing moved session") };
    assert_eq!(row.tab_id.as_deref(), Some(TAB));
    assert_eq!(row.state, "idle");
    assert!(resolve_tab(OLD, &tabs, &sessions).unwrap().is_none());
    assert_eq!(resolve_tab(TAB, &tabs, &sessions).unwrap().unwrap().name.as_deref(), Some("mux"));
}

#[test]
fn only_an_empty_conversation_keeps_a_place_on_the_roster() {
    for unbound in [
        json!({"extra":{"conversation":{"agent_session":{"session":null,"harness":null}}}}),
        json!({"agent":{"bound":false, "session":null}}),
        json!({}),
    ] {
        let mut tab = unbound;
        tab["id"] = json!(TAB);
        tab["content_kind"] = json!("conversation");
        let tabs = [
            tab,
            json!({"id":OLD, "content_kind":"browser"}),
            json!({"id":"tab_a", "content_kind":"terminal"}),
        ];
        let rows = join(A, None, &tabs, &[]);
        let [row] = rows.as_slice() else { panic!("expected one empty conversation") };
        assert!(row.session.is_none() && row.agent_link.is_none());
        assert_eq!(row.tab_link, tab_link(TAB));
        assert!(resolve_tab(TAB, &tabs, &[]).unwrap().is_none());
        assert!(resolve_tab(OLD, &tabs, &[]).unwrap().is_none());
    }
}

#[test]
fn env_only_rows_match_the_workspace_key_and_sort_live_before_name() {
    let mut sessions = [
        chat("alice", "closed"),
        chat("zoe", "waiting"),
        chat("mike", "ready"),
        chat("dave", "running"),
        chat("elsewhere", "running"),
    ];
    for s in sessions.iter_mut().take(4) {
        s.workspace_id = Some("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA".into());
    }
    sessions.last_mut().unwrap().workspace_id = Some(B.into());
    let rows = join(B, Some("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), &[], &sessions);
    assert_eq!(
        rows.iter().map(|r| (r.session.as_deref(), r.state)).collect::<Vec<_>>(),
        [
            (Some("dave"), "live"),
            (Some("elsewhere"), "live"),
            (Some("zoe"), "live"),
            (Some("alice"), "ended"),
            (Some("mike"), "idle")
        ]
    );
    assert_eq!(join(A, None, &[], &sessions).len(), 4);
    assert!(rows.iter().all(|r| r.source == "env" && r.tab_id.is_none()));
}

#[test]
fn terminal_surface_follows_its_tab_and_ended_occupants_do_not_resolve() {
    let tabs = [json!({"id":TAB, "content_kind":"terminal", "workspace_id":B,
        "content_id":"term_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "pane_id":"pane_terminal"})];
    let mut old = chat("alice", "closed");
    old.tab_id = Some(TAB.into());
    let mut current = chat("zoe", "ready");
    current.tab_id = Some("term_eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee".into());
    let mut gone = chat("gone", "disconnected");
    gone.tab_id = Some(TAB.into());
    let sessions = [old, gone, current];
    let rows = join(B, None, &tabs, &sessions);
    let [row] = rows.as_slice() else { panic!("expected one terminal agent") };
    assert_eq!(row.session.as_deref(), Some("zoe"));
    assert_eq!(row.tab_id.as_deref(), Some(TAB));
    assert_eq!(row.pane_id.as_deref(), Some("pane_terminal"));
    assert_eq!(resolve_tab(TAB, &tabs, &sessions).unwrap().unwrap().session, row.session);
}

#[test]
fn each_build_resolves_the_same_tab_and_mints_release_links() {
    for scheme in ["cmux", "cmux-nightly", "cmux-rc", "cmux-dev", "cmux-dev-try-7", "cmux.next"] {
        let link = format!("{scheme}://tab/{TAB}");
        let row = resolve_tab(&link, &[conversation()], &[]).unwrap().unwrap();
        assert_eq!(row.session.as_deref(), Some("mux"));
        assert_eq!(row.tab_link, Some(format!("cmux://tab/{TAB}")));
        assert_eq!(workspace_id(&format!("{scheme}://workspace/{A}?machine=mac")).unwrap(), A);
    }
    assert_eq!(tab_link("CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"), tab_link(TAB));
    assert_eq!(workspace_id(A).unwrap(), A);
}

#[test]
fn other_schemes_wrong_targets_and_invalid_link_parts_are_rejected() {
    for scheme in ["https", "notcmux", "cmux-", "cmux--x", "cmux-dev_tag", "cmux-AA", "cmuxx"] {
        assert!(resolve_tab(&format!("{scheme}://tab/{TAB}"), &[conversation()], &[]).is_err());
        assert!(workspace_id(&format!("{scheme}://workspace/{A}")).is_err());
    }
    assert!(tab_id(&format!("cmux://workspace/{TAB}")).is_err());
    assert!(tab_id(&format!("cmux://tab/{TAB}/extra")).is_err());
    assert!(tab_id("tab_").is_err());
    assert!(workspace_id(TAB).is_err());
    assert!(agent_link("claude", "s?message=other").is_none());
    assert!(agent_link("other/harness", "id").is_none());
}

/// The app's `extra.agent` (cmux-tui-core `tab_agent.rs`) names the resident session: a tab link
/// resolves to it, and an unbound one means an empty agent tab.
#[test]
fn the_apps_extra_agent_names_the_resident_session() {
    let tab = |agent: Value| {
        json!({"id":TAB, "pane_id":"pane_x", "content_kind":"conversation", "workspace_id":A,
            "extra":{"agent":agent,
                "conversation":{"agent_session":{"session":"stale","harness":"codex"}}}})
    };
    let bound = [tab(json!({"session":"mux","harness":"agent-a","host":"install:mac-a",
        "host_name":"mac","bound":true}))];
    let row = resolve_tab(&format!("cmux-rc://tab/{TAB}"), &bound, &[]).unwrap().unwrap();
    assert_eq!(row.session.as_deref(), Some("mux"));
    assert_eq!(row.host_name.as_deref(), Some("mac"));
    assert_eq!(join(A, None, &bound, &[]).len(), 1);
    let empty = [tab(json!({"session":null,"harness":null,"bound":false}))];
    assert!(resolve_tab(TAB, &empty, &[]).unwrap().is_none());
    let rows = join(A, None, &empty, &[]);
    assert!(rows.len() == 1 && rows[0].session.is_none());
}

#[test]
fn moved_chat_uses_the_bound_peer_and_exposes_the_mux_id_for_native_tabs() {
    let mut local = chat("mux", "closed");
    local.host_name = Some("old".into());
    local.agent_session_id = Some("native".into());
    let mut peer = chat("mux", "ready");
    peer.host_name = Some("peer".into());
    peer.agent_session_id = Some("native".into());
    peer.details.lane_state = Some("failed".into());
    let sessions = [local, peer];
    for id in ["mux", "native"] {
        let tab = json!({"id": TAB, "agent": {"session": id, "host_name": "peer"}});
        let rows = serde_json::to_value(join(A, None, &[tab], &sessions)).unwrap();
        assert_eq!(rows[0]["session"], id);
        assert_eq!(rows[0]["state"], "idle");
        assert_eq!(rows[0]["lane_state"], "failed");
        if id == "native" {
            assert_eq!(rows[0]["acp_session"], "mux");
        } else {
            assert!(rows[0].get("acp_session").is_none());
        }
    }
    let tab = json!({"id": TAB, "agent": {"session": "mux", "host": "old"}});
    let row = resolve_tab(TAB, &[tab], &sessions).unwrap().unwrap();
    assert_eq!(row.state, "ended");
    let tab = json!({"id": TAB, "agent": {"session": "mux"}});
    let row = resolve_tab(TAB, &[tab], &sessions).unwrap().unwrap();
    assert_eq!(row.state, "idle");
}
