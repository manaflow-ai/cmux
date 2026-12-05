use super::*;

fn test_mux() -> Arc<Mux> {
    Mux::new_for_test("frontend-browser-history", crate::SurfaceOptions::default())
}

fn run_json_command(mux: &Arc<Mux>, request: Value) -> anyhow::Result<Value> {
    let command: Command = serde_json::from_value(request)?;
    let writer = MessageWriter::new(QueuedSink {
        outbound: Arc::new(BoundedOutbound::default()),
        control: None,
    });
    handle_command(mux, mux.local_test_client(0), command, &writer)
}

#[test]
fn cmux_next_frontend_browser_history_commands_round_trip() {
    let mux = test_mux();
    assert!(advertised_capabilities(false).contains(&FRONTEND_BROWSER_HISTORY_CAPABILITY));
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let created = run_json_command(
        &mux,
        json!({
            "cmd":"new-frontend-browser-tab",
            "pane": pane,
            "url":"https://cmux.com",
            "engine":"webkit",
        }),
    )
    .unwrap();
    let surface = created["surface"].as_u64().unwrap();
    let get = json!({"cmd":"get-frontend-browser-history","surface":surface});
    assert!(run_json_command(&mux, get.clone()).unwrap()["history"].is_null());

    let history = json!({
        "entries": [{"url":"https://cmux.com"}, {"url":"https://cmux.com/docs"}],
        "index": 1,
        "scroll": {"x": 0, "y": 480.5},
    });
    let stored = run_json_command(
        &mux,
        json!({"cmd":"set-frontend-browser-history","surface":surface,"history":history}),
    )
    .unwrap();
    assert_eq!(stored["surface"], surface);
    let read = run_json_command(&mux, get.clone()).unwrap();
    assert_eq!(read["surface"], surface);
    assert_eq!(read["history"], history);
    // The history stays out of the tree.
    let tree = run_json_command(&mux, json!({"cmd":"list-workspaces"})).unwrap();
    assert!(!tree.to_string().contains("cmux.com/docs"));

    // Non-object and oversized values are bad requests that keep the
    // stored history; `history` is required, and `null` clears it.
    for rejected in [json!([]), json!("text"), json!(1), json!(true)] {
        let error = run_json_command(
            &mux,
            json!({"cmd":"set-frontend-browser-history","surface":surface,"history":rejected}),
        )
        .unwrap_err();
        assert!(error.to_string().contains("bad request"), "{error}");
    }
    let oversized = json!({
        "pad": "x".repeat(64 * 1024),
    });
    let error = run_json_command(
        &mux,
        json!({"cmd":"set-frontend-browser-history","surface":surface,"history":oversized}),
    )
    .unwrap_err();
    assert!(error.to_string().contains("exceeds"), "{error}");
    assert!(
        run_json_command(&mux, json!({"cmd":"set-frontend-browser-history","surface":surface}))
            .is_err()
    );
    assert_eq!(run_json_command(&mux, get.clone()).unwrap()["history"], history);
    run_json_command(
        &mux,
        json!({"cmd":"set-frontend-browser-history","surface":surface,"history":null}),
    )
    .unwrap();
    assert!(run_json_command(&mux, get).unwrap()["history"].is_null());

    // A PTY tab is not a frontend browser.
    let error = run_json_command(
        &mux,
        json!({"cmd":"set-frontend-browser-history","surface":terminal,"history":{}}),
    )
    .unwrap_err();
    assert!(error.to_string().contains("frontend-rendered"), "{error}");
    assert!(
        run_json_command(&mux, json!({"cmd":"get-frontend-browser-history","surface":terminal}),)
            .is_err()
    );
}

/// `frontend-browser-tab-engine-v1`: `update-frontend-browser-tab` moves a
/// tab's engine in place; a bad engine is a bad request that writes nothing,
/// not even the location sent beside it.
#[test]
fn cmux_next_update_frontend_browser_tab_moves_the_engine() {
    let mux = test_mux();
    assert!(advertised_capabilities(false).contains(&FRONTEND_BROWSER_TAB_ENGINE_CAPABILITY));
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let created = run_json_command(
        &mux,
        json!({"cmd":"new-frontend-browser-tab","pane": pane,"url":"https://listen.tidal.com","engine":"cef"}),
    )
    .unwrap();
    let surface = created["surface"].as_u64().unwrap();
    let error = run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":surface,"url":"https://x.example","engine":"gecko"}),
    )
    .unwrap_err();
    assert!(error.to_string().contains("bad request"), "{error}");
    let moved = run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":surface,"engine":"webkit"}),
    )
    .unwrap();
    assert_eq!(moved["engine"], "webkit");
    assert_ne!(moved["url"], "https://x.example");
    assert_eq!(moved["changed"], true);
    let again = run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":surface,"engine":"webkit"}),
    )
    .unwrap();
    assert_eq!(again["changed"], false);
}

/// `frontend-browser-tab-agent-v1`: `update-frontend-browser-tab {agent}`
/// makes the tab that agent's own (the app's `browser right` tab); a bad
/// name writes nothing, a tab without it stays the person's, and a second
/// claim keeps the page the agent opened as its reuse key.
#[test]
fn cmux_next_update_frontend_browser_tab_claims_an_agent_tab() {
    let mux = test_mux();
    assert!(advertised_capabilities(false).contains(&FRONTEND_BROWSER_TAB_AGENT_CAPABILITY));
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let open = |url: &str| {
        run_json_command(
            &mux,
            json!({"cmd":"new-frontend-browser-tab","pane": pane,"url":url,"engine":"webkit"}),
        )
        .unwrap()["surface"]
            .as_u64()
            .unwrap()
    };
    let agents = open("https://example.com/a");
    let persons = open("https://example.com/p");

    let error = run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":agents,"agent":""}),
    )
    .unwrap_err();
    assert!(error.to_string().contains("agent must be"), "{error}");
    assert_eq!(mux.agent_of_browser_tab(agents), None);

    let claimed = run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":agents,"agent":"lane-7"}),
    )
    .unwrap();
    assert_eq!(claimed["agent"], "lane-7");
    assert_eq!(mux.agent_of_browser_tab(agents).as_deref(), Some("lane-7"));
    assert_eq!(mux.agent_of_browser_tab(persons), None);
    let untouched = run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":persons,"title":"Mine"}),
    )
    .unwrap();
    assert!(untouched["agent"].is_null());

    // The agent navigates, then uses the tab again: it is still found by
    // the page it opened.
    run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":agents,"url":"https://example.com/b"}),
    )
    .unwrap();
    run_json_command(
        &mux,
        json!({"cmd":"update-frontend-browser-tab","surface":agents,"agent":"lane-7"}),
    )
    .unwrap();
    assert_eq!(mux.reuse_agent_browser_tab("lane-7", "https://example.com/a"), Some(agents));
    assert_eq!(mux.reuse_agent_browser_tab("lane-8", "https://example.com/a"), None);
}

/// `frontend-browser-tab-person-v1`: a tab the app shows (`in_view`) is
/// never closed, however long the agent leaves it; once off screen its idle
/// period starts again, and it closes after that. A tab the person used
/// (`person`) loses its agent for good: never closed, claimed or reused.
#[test]
fn cmux_next_a_shown_or_person_used_agent_tab_is_never_closed() {
    use std::time::{Duration, Instant};
    let mux = test_mux();
    assert!(advertised_capabilities(false).contains(&FRONTEND_BROWSER_TAB_PERSON_CAPABILITY));
    let terminal = mux.new_workspace(None, None).unwrap().id;
    let pane = mux.with_state(|state| state.pane_of(terminal)).unwrap();
    let open = |url: &str| {
        let surface = run_json_command(
            &mux,
            json!({"cmd":"new-frontend-browser-tab","pane": pane,"url":url,"engine":"webkit"}),
        )
        .unwrap()["surface"]
            .as_u64()
            .unwrap();
        run_json_command(
            &mux,
            json!({"cmd":"update-frontend-browser-tab","surface":surface,"agent":"lane-7"}),
        )
        .unwrap();
        surface
    };
    let shown = open("https://example.com/shown");
    let used = open("https://example.com/used");
    let unused = open("https://example.com/unused");
    let update = |request: Value| run_json_command(&mux, request).unwrap();

    update(json!({"cmd":"update-frontend-browser-tab","surface":shown,"in_view":true}));
    let taken = update(json!({"cmd":"update-frontend-browser-tab","surface":used,"person":true}));
    assert!(taken["agent"].is_null(), "the person's tab has no agent: {taken}");

    let later = Instant::now() + Duration::from_secs(31 * 60);
    let (closed, _) = mux.reap_agent_browser_tabs_until_next(later);
    assert_eq!(closed, vec![unused], "only the unused, unshown agent tab closes");
    assert!(mux.surface(shown).is_some() && mux.surface(used).is_some());

    // The person's tab is never the agent's again.
    update(json!({"cmd":"update-frontend-browser-tab","surface":used,"agent":"lane-7"}));
    assert_eq!(mux.agent_of_browser_tab(used), None);
    assert_eq!(mux.reuse_agent_browser_tab("lane-7", "https://example.com/used"), None);

    // Off screen, the shown tab's idle period restarts, then it closes.
    update(json!({"cmd":"update-frontend-browser-tab","surface":shown,"in_view":false}));
    let (closed, next) = mux.reap_agent_browser_tabs_until_next(Instant::now());
    assert!(closed.is_empty());
    assert!(next.is_some());
    let (closed, _) =
        mux.reap_agent_browser_tabs_until_next(Instant::now() + Duration::from_secs(31 * 60));
    assert_eq!(closed, vec![shown]);
    let (closed, _) =
        mux.reap_agent_browser_tabs_until_next(Instant::now() + Duration::from_secs(5 * 3600));
    assert!(closed.is_empty() && mux.surface(used).is_some(), "the person's tab stays");
}
