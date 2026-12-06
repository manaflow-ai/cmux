use super::*;

const OWN_WS: &str = "ws_11111111111111111111111111111111";
const OWN_SCREEN: &str = "screen_22222222222222222222222222222222";
const OWN_PANE: &str = "pane_33333333333333333333333333333333";
const OTHER_PANE: &str = "pane_44444444444444444444444444444444";

const FRONT_WS: &str = "ws_77777777777777777777777777777777";
const FRONT_PANE: &str = "pane_88888888888888888888888888888888";

/// A chat the app places: its workspace, screen, pane and tab. The person
/// looks at another workspace.
fn placed() -> Fake {
    Fake {
        focus: Some(json!({"window": "win_a", "workspace": FRONT_WS, "pane": FRONT_PANE})),
        caller: Some(json!({
            "agent_session": "01a17599",
            "workspace": OWN_WS,
            "screen": OWN_SCREEN,
            "pane": OWN_PANE,
            "tab": "tab_55555555555555555555555555555555",
        })),
        ..Fake::default()
    }
}

fn sent_params(server: &Server<Fake>) -> Value {
    server.backend.last("resource")["request"]["params"].clone()
}

/// The repro: the person looks at another workspace while the agent's
/// script splits `current`. The split lands beside the chat.
#[test]
fn current_is_the_callers_own_place_not_the_focused_one() {
    let mut server = code_mode_server(placed());
    let result = call(
        &mut server,
        "cmux_exec",
        json!({"script": "return await cmux.pane_split({workspace: 'current', pane: 'current', direction: 'right'});"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let params = sent_params(&server);
    assert_eq!(params["workspace"], OWN_WS);
    assert_eq!(params["pane"], OWN_PANE);
}

#[test]
fn every_level_of_a_current_chain_is_the_callers() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "screen_layout_export", json!({"workspace": "current", "screen": "current"}));
    let params = sent_params(&server);
    assert_eq!(params["workspace"], OWN_WS);
    assert_eq!(params["screen"], OWN_SCREEN);
}

/// `focused` is what the app shows, not the daemon's active workspace,
/// which can differ from it.
#[test]
fn focused_is_what_the_app_shows() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "pane_list", json!({"workspace": "focused"}));
    assert_eq!(sent_params(&server)["workspace"], FRONT_WS);
    // `focused` alone needs no caller lookup.
    assert!(server.backend.sent.borrow().iter().all(|sent| sent["kind"] != "caller"));

    // The app's focus names no screen: the focused workspace's active one.
    call(
        &mut server,
        "pane_split",
        json!({"workspace": "focused", "screen": "focused", "pane": "current", "direction": "right"}),
    );
    let params = sent_params(&server);
    assert_eq!(params["workspace"], FRONT_WS);
    assert_eq!(params["screen"], "current");
    assert_eq!(params["pane"], "current");
}

/// An app that cannot report its focus leaves the daemon's `current`.
#[test]
fn focused_without_an_app_focus_is_the_daemons_current() {
    let mut server = Server::new(Fake { focus: None, ..placed() }, None);
    call(&mut server, "pane_list", json!({"workspace": "focused"}));
    assert_eq!(sent_params(&server)["workspace"], "current");
}

/// Below another object, `current` is that object's active child, as the
/// daemon has always read it.
#[test]
fn current_under_another_object_keeps_the_daemons_meaning() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "pane_split", json!({"pane": OTHER_PANE, "direction": "down"}));
    assert_eq!(sent_params(&server)["pane"], OTHER_PANE);

    let other_ws = "ws_66666666666666666666666666666666";
    call(&mut server, "screen_layout_export", json!({"workspace": other_ws, "screen": "current"}));
    let params = sent_params(&server);
    assert_eq!(params["workspace"], other_ws);
    assert_eq!(params["screen"], "current");

    call(&mut server, "pane_list", json!({"workspace": "focused", "screen": "current"}));
    let params = sent_params(&server);
    assert_eq!(params["workspace"], FRONT_WS);
    assert_eq!(params["screen"], "current");
}

/// Naming the caller's own workspace by id keeps the chain the caller's.
#[test]
fn current_under_the_callers_own_id_is_still_the_callers() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "screen_layout_export", json!({"workspace": OWN_WS, "screen": "current"}));
    assert_eq!(sent_params(&server)["screen"], OWN_SCREEN);
}

/// A unique prefix of the caller's own workspace is still the caller's.
#[test]
fn current_under_a_prefix_of_the_callers_own_id_is_still_the_callers() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "screen_layout_export", json!({"workspace": "ws_1111", "screen": "current"}));
    assert_eq!(sent_params(&server)["screen"], OWN_SCREEN);
}

/// A client with no caller identity (Claude Code in a plain terminal) keeps
/// the daemon's `current`.
#[test]
fn no_caller_identity_keeps_the_daemons_current() {
    let mut server = Server::new(Fake::default(), None);
    call(&mut server, "pane_list", json!({"workspace": "current"}));
    assert_eq!(sent_params(&server)["workspace"], "current");
}

/// A chat the app cannot place fails closed rather than act on whatever
/// workspace is in front.
#[test]
fn an_unplaced_caller_fails_closed() {
    let mut server = Server::new(Fake { caller: Some(Value::Null), ..Fake::default() }, None);
    let result = call(&mut server, "pane_list", json!({"workspace": "current"}));
    assert_eq!(result["isError"], true);
    assert_eq!(result["structuredContent"]["error"]["code"], "caller.unresolved");
    assert!(server.backend.sent.borrow().iter().all(|sent| sent["kind"] != "resource"));
}

/// The app answers an agent session it has no chat for with `found: false`
/// and no ids (seen live, 2026-10-25): that fails closed too.
#[test]
fn a_caller_the_app_does_not_find_fails_closed() {
    let caller = json!({"agent_session": "01a17599", "found": false, "is_caller": true, "terminal_id": null});
    let mut server = Server::new(Fake { caller: Some(caller), ..Fake::default() }, None);
    let result = call(&mut server, "pane_list", json!({"workspace": "current"}));
    assert_eq!(result["isError"], true);
    assert_eq!(result["structuredContent"]["error"]["code"], "caller.unresolved");
    assert!(server.backend.sent.borrow().iter().all(|sent| sent["kind"] != "resource"));
}

/// Another session has no caller in it: `current` there is the daemon's.
#[test]
fn another_session_is_not_resolved_against_the_caller() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "pane_list", json!({"workspace": "current", "session": "other"}));
    assert_eq!(sent_params(&server)["workspace"], "current");
}

const RIGHT_PANE: &str = "pane_99999999999999999999999999999999";

fn sent_resources(server: &Server<Fake>) -> Vec<Value> {
    server.backend.sent.borrow().iter().filter(|sent| sent["kind"] == "resource").cloned().collect()
}

/// The repro: an agent asked to open a terminal "to the right" named no
/// pane, and the terminal opened in Home. It goes to the column right of
/// the agent's own chat.
#[test]
fn a_terminal_with_no_place_opens_in_the_column_right_of_the_chat() {
    let fake =
        Fake { beside: json!({"pane": RIGHT_PANE, "placement": "existing_column"}), ..placed() };
    let mut server = Server::new(fake, None);
    let result = call(
        &mut server,
        "tab_create_terminal",
        json!({"shell": "cmux chief", "name": "Chief TUI"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let sent = sent_resources(&server);
    assert_eq!(sent.len(), 1);
    let request = &sent[0]["request"];
    assert_eq!(request["operation"], "tab.create_terminal");
    assert_eq!(request["params"]["workspace"], OWN_WS);
    assert_eq!(request["params"]["pane"], RIGHT_PANE);
    assert_eq!(request["params"]["name"], "Chief TUI");
}

/// `pane: "current"` is the chat's own pane, which a new tab would cover: models write
/// it by reflex for "on my right" (tests/tool-evals r13a), so it goes beside the chat
/// like no pane. The chat's pane named by its id is still obeyed.
#[test]
fn a_terminal_for_the_current_pane_opens_beside_the_chat() {
    let fake =
        Fake { beside: json!({"pane": RIGHT_PANE, "placement": "existing_column"}), ..placed() };
    let mut server = Server::new(fake, None);
    for arguments in [
        json!({"pane": "current", "name": "w"}),
        json!({"workspace": "current", "pane": "current", "name": "w"}),
        json!({"pane": OWN_PANE, "name": "w"}),
    ] {
        let result = call(&mut server, "tab_create_terminal", arguments);
        assert_ne!(result["isError"], true, "{result}");
    }
    let sent = sent_resources(&server);
    let creates: Vec<&Value> =
        sent.iter().filter(|s| s["request"]["operation"] == "tab.create_terminal").collect();
    assert_eq!(creates.len(), 3, "{sent:?}");
    assert_eq!(creates[0]["request"]["params"]["pane"], RIGHT_PANE, "{}", creates[0]);
    assert_eq!(creates[1]["request"]["params"]["pane"], RIGHT_PANE, "{}", creates[1]);
    assert_eq!(creates[2]["request"]["params"]["pane"], OWN_PANE, "{}", creates[2]);
}

/// With no column right of the chat, a split right of the chat makes one,
/// running the command, and the new tab gets the asked name.
#[test]
fn a_terminal_with_no_place_and_no_column_makes_one_beside_the_chat() {
    let fake = Fake {
        beside: json!({"pane": null, "placement": "new_column"}),
        resource_result: Some(json!({"tab_id": "tab_new", "pane_id": "pane_new"})),
        ..placed()
    };
    let mut server = Server::new(fake, None);
    let result = call(
        &mut server,
        "tab_create_terminal",
        json!({"shell": "cmux chief", "name": "Chief TUI", "idempotency_key": "k1"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let sent = sent_resources(&server);
    let ops = sent.iter().map(|s| s["request"]["operation"].clone()).collect::<Vec<_>>();
    assert_eq!(ops, vec![json!("pane.split"), json!("tab.rename")]);
    let split = &sent[0]["request"];
    assert_eq!(split["params"]["workspace"], OWN_WS);
    assert_eq!(split["params"]["pane"], OWN_PANE);
    assert_eq!(split["params"]["direction"], "right");
    assert_eq!(split["params"]["shell"], "cmux chief");
    assert_eq!(split["idempotency_key"], "k1-beside");
    let rename = &sent[1]["request"];
    assert_eq!(rename["params"]["tab"], "tab_new");
    assert_eq!(rename["params"]["name"], "Chief TUI");
    assert_eq!(rename["idempotency_key"], "k1-name");
}

/// The column right of the chat is one browser pane: a terminal splits below it,
/// in that column, never a third column (Leo 2026-10-31: "you only need the
/// rightmost botom auto split when there's a terminal that gets opened when
/// there's already a browser"). A pane that already holds a terminal takes it.
#[test]
fn a_terminal_beside_a_lone_browser_splits_below_it_and_reuses_a_terminal_pane() {
    let fake = Fake {
        beside: json!({"pane": RIGHT_PANE, "placement": "existing_column",
                       "panes": [{"id": RIGHT_PANE, "kinds": ["browser"]}]}),
        resource_result: Some(json!({"tab_id": "tab_new", "pane_id": "pane_new"})),
        ..placed()
    };
    let mut server = Server::new(fake, None);
    let result =
        call(&mut server, "tab_create_terminal", json!({"shell": "make dev", "name": "dev"}));
    assert_ne!(result["isError"], true, "{result}");
    let sent = sent_resources(&server);
    let split = &sent[0]["request"];
    assert_eq!(split["operation"], "pane.split");
    assert_eq!(split["params"]["pane"], RIGHT_PANE);
    assert_eq!(split["params"]["direction"], "down");
    assert!(split["params"].get("viewport_width").is_none(), "{split}");

    let fake = Fake {
        beside: json!({"pane": RIGHT_PANE, "placement": "existing_column", "panes": [
            {"id": RIGHT_PANE, "kinds": ["browser"]}, {"id": "pane_term", "kinds": ["terminal"]}]}),
        ..placed()
    };
    let mut server = Server::new(fake, None);
    let result = call(&mut server, "tab_create_terminal", json!({"name": "w"}));
    assert_ne!(result["isError"], true, "{result}");
    let sent = sent_resources(&server);
    assert_eq!(sent.len(), 1, "{sent:?}");
    assert_eq!(sent[0]["request"]["operation"], "tab.create_terminal");
    assert_eq!(sent[0]["request"]["params"]["pane"], "pane_term");
}

/// A link with no workspace opened in Home. An agent's link goes to the
/// app's `browser.open_split`, whose beside_caller rule places it right of
/// the chat, and never to the daemon's Home default.
#[test]
fn a_link_with_no_workspace_opens_beside_the_chat_through_the_app() {
    let mut server = Server::new(placed(), None);
    let result = call(
        &mut server,
        "workspace_open_url",
        json!({"url": "https://example.com", "idempotency_key": "u1"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    assert!(sent_resources(&server).is_empty(), "the daemon got the link");
    let app = server.backend.last("app");
    assert_eq!(app["method"], "browser.open_split");
    assert_eq!(app["params"]["url"], "https://example.com");
    assert_eq!(app["params"]["focus"], false);
    assert_eq!(app["key"], "u1");
}

/// A named place, another session, or a client the app does not place
/// keeps what it asked for.
#[test]
fn a_named_place_or_an_unplaced_client_keeps_its_target() {
    let mut server = Server::new(placed(), None);
    call(&mut server, "tab_create_terminal", json!({"pane": OTHER_PANE}));
    assert_eq!(sent_params(&server)["pane"], OTHER_PANE);

    let mut server = Server::new(Fake::default(), None);
    call(&mut server, "tab_create_terminal", json!({"shell": "true"}));
    assert!(sent_params(&server).get("pane").is_none());

    let mut server = Server::new(Fake::default(), None);
    call(&mut server, "workspace_open_url", json!({"url": "https://example.com"}));
    assert!(sent_params(&server).get("workspace").is_none());
}

/// #26648: an agent's `current` browser is the one nearest its chat, which
/// the app reports, not the daemon's active tab, which follows the person's
/// focus into another window.
#[test]
fn a_current_browser_is_the_one_nearest_the_caller() {
    let near = "tab_99999999999999999999999999999999";
    let fake = Fake {
        browser: Some(
            json!({"tab": near, "pane": OTHER_PANE, "screen": OWN_SCREEN, "workspace": OWN_WS,
                   "session": null}),
        ),
        ..placed()
    };
    let mut server = Server::new(fake, None);
    let result = call(
        &mut server,
        "browser_back",
        json!({"workspace": "current", "tab": "current", "browser": "current"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let params = sent_params(&server);
    assert_eq!(params["tab"], near);
    assert_eq!(params["browser"], "current");
    // The daemon reads a `current` browser only below a full chain of ids.
    assert_eq!(params["pane"], OTHER_PANE);
    assert_eq!(params["screen"], OWN_SCREEN);
    assert_eq!(params["workspace"], OWN_WS);
}

/// With no browser near the chat the call is refused: it never falls through
/// to the person's focused browser in another window.
#[test]
fn a_caller_with_no_browser_near_it_is_refused() {
    let fake = Fake { browser: Some(Value::Null), ..placed() };
    let mut server = Server::new(fake, None);
    let result = call(&mut server, "browser_back", json!({"browser": "current"}));
    assert_eq!(result["isError"], true, "{result}");
    assert!(server.backend.sent.borrow().iter().all(|sent| sent["kind"] != "resource"));
}

/// Wraps `Fake` with queued caller identities, stale-pane rejections, `pane.list` answers and
/// queued `action.run` responses so stale-`current` self-healing tests live here without growing
/// `mcp/tests.rs`.
struct StaleBackend {
    inner: Fake,
    callers: RefCell<std::collections::VecDeque<Value>>,
    stale_panes: Vec<String>,
    pane_lists: RefCell<std::collections::VecDeque<Value>>,
    action_queue: RefCell<std::collections::VecDeque<Result<Value, Value>>>,
}

impl Backend for StaleBackend {
    fn resource(
        &self,
        session: Option<&str>,
        plan: RequestPlan,
        prefixes: &[Prefix],
    ) -> Result<Value, CallFailure> {
        let request = request_value(&plan).expect("a valid request");
        let key = request.get("idempotency_key").and_then(Value::as_str).map(str::to_owned);
        if let Some(pane) = request["params"].get("pane").and_then(Value::as_str)
            && self.stale_panes.iter().any(|stale| stale == pane)
        {
            self.inner.sent.borrow_mut().push(json!({
                "kind": "resource",
                "session": session,
                "request": request,
                "prefixes": prefixes.len(),
            }));
            return Err(CallFailure {
                kind: FailureKind::Rejected,
                error: json!({
                    "code": "selector.not_found",
                    "message": format!("no pane matches {pane:?}"),
                    "details": {"scope": "pane", "selector": pane},
                    "retryable": false,
                }),
                idempotency_key: key,
            });
        }
        if request["operation"] == "pane.list"
            && let Some(panes) = self.pane_lists.borrow_mut().pop_front()
        {
            self.inner.sent.borrow_mut().push(json!({
                "kind": "resource",
                "session": session,
                "request": request,
                "prefixes": prefixes.len(),
            }));
            return Ok(panes);
        }
        self.inner.resource(session, plan, prefixes)
    }

    fn app(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
        idempotency_key: Option<&str>,
        mutation: bool,
    ) -> Result<Value, CallFailure> {
        if method == "action.run"
            && let Some(next) = self.action_queue.borrow_mut().pop_front()
        {
            self.inner.sent.borrow_mut().push(json!({
                "kind": "app",
                "method": method,
                "params": params,
                "key": idempotency_key,
                "mutation": mutation,
            }));
            return match next {
                Ok(result) => Ok(json!({"result": result})),
                Err(error) => Err(CallFailure {
                    kind: FailureKind::Rejected,
                    error,
                    idempotency_key: idempotency_key.map(str::to_owned),
                }),
            };
        }
        self.inner.app(method, params, timeout, idempotency_key, mutation)
    }

    fn browser(
        &self,
        request: browser_tools::Request,
        mutation: bool,
    ) -> Result<Value, CallFailure> {
        self.inner.browser(request, mutation)
    }

    fn identity(&self) -> Result<Option<Value>, CallFailure> {
        if let Some(caller) = self.callers.borrow_mut().pop_front() {
            self.inner.sent.borrow_mut().push(json!({"kind": "caller"}));
            return Ok(Some(json!({"caller": caller, "beside": self.inner.beside})));
        }
        self.inner.identity()
    }

    fn focus(&self) -> Result<Option<Value>, CallFailure> {
        self.inner.focus()
    }

    fn caller_terminal(&self) -> Option<String> {
        self.inner.caller_terminal()
    }

    fn session_events(
        &self,
        session: Option<&str>,
        cursor: Option<&Value>,
        deadline: Instant,
        tick: Duration,
        on_wake: &mut dyn FnMut(Option<&Value>) -> bool,
    ) -> Result<(), CallFailure> {
        self.inner.session_events(session, cursor, deadline, tick, on_wake)
    }
}

fn stale_call(server: &mut Server<StaleBackend>, name: &str, arguments: Value) -> Value {
    server.call(&json!({"name": name, "arguments": arguments})).expect("a tool result")
}

fn stale_sent_resources(server: &Server<StaleBackend>) -> Vec<Value> {
    server
        .backend
        .inner
        .sent
        .borrow()
        .iter()
        .filter(|item| item["kind"] == "resource")
        .cloned()
        .collect()
}

fn file_open_actions() -> Value {
    let mut actions = fixture_actions();
    actions["actions"].as_array_mut().unwrap().push(json!({
        "id": "file.open", "title": "Open File", "cli_name": "file open", "cli": true,
        "targets": ["pane"], "arguments": [{"name": "path", "kind": "string", "required": false}],
        crate::app_identity::ACTION_SURFACE_PLAN: {"cli": "offered", "mcp": "offered"},
    }));
    actions
}

/// When `system.identify` first returns a stale pre-restart pane id and then catches up on the
/// synced refresh, a `current`-scoped call self-heals transparently on the first attempt.
#[test]
fn stale_current_pane_self_heals_by_refreshing_identity() {
    // test-category: guard why=stale system.identify pane must self-heal via synced refresh instead of failing with opaque not_found
    let dead = "pane_d233e51c4c9b300b147b76ee93de642e";
    let live = "pane_e8423cdb39f1aa1d044c09d2a98a9d34";
    let backend = StaleBackend {
        inner: Fake { resource_result: Some(json!({"pane": null})), ..placed() },
        callers: RefCell::new(
            [
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": dead, "tab": "tab_1"}),
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": live, "tab": "tab_1"}),
            ]
            .into(),
        ),
        stale_panes: vec![dead.into()],
        pane_lists: RefCell::default(),
        action_queue: RefCell::default(),
    };
    let mut server = Server::new(backend, None);
    let result = stale_call(
        &mut server,
        "pane_neighbor_get",
        json!({"pane": "current", "direction": "right"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let sent = stale_sent_resources(&server);
    assert_eq!(sent.len(), 2, "expected initial dead attempt + healed retry: {sent:?}");
    assert_eq!(sent[0]["request"]["params"]["pane"], dead);
    assert_eq!(sent[1]["request"]["params"]["pane"], live);
}

/// When `system.identify` keeps returning a stale pane id (e.g. app mirror still catching up
/// after a server restart), `open({ kind: "file", path, where: "right" })` without an explicit
/// `pane` falls back to the caller workspace's live daemon pane and succeeds.
#[test]
fn open_self_heals_stale_current_pane_via_caller_workspace_live_pane() {
    // test-category: guard why=open without explicit pane must fall back to caller workspace live pane when system.identify is stale
    let dead = "pane_d233e51c4c9b300b147b76ee93de642e";
    let live = "pane_e8423cdb39f1aa1d044c09d2a98a9d34";
    let split = "pane_99999999999999999999999999999999";
    let backend = StaleBackend {
        inner: Fake {
            actions: file_open_actions(),
            caller: Some(
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": dead, "tab": "tab_1"}),
            ),
            resource_result: Some(json!({"pane": null, "pane_id": split})),
            ..placed()
        },
        callers: RefCell::default(),
        stale_panes: vec![dead.into()],
        pane_lists: RefCell::new(
            [
                json!([{"id": live, "screen_id": OWN_SCREEN, "focused": true}]),
                json!([{"id": live, "screen_id": OWN_SCREEN, "focused": true}]),
            ]
            .into(),
        ),
        action_queue: RefCell::default(),
    };
    let mut server = Server::new(backend, None);
    let result = stale_call(
        &mut server,
        "open",
        json!({"kind": "file", "path": "/tmp/audit/index.html", "where": "right"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let sent = stale_sent_resources(&server);
    let split_req = sent.iter().find(|s| {
        s["request"]["operation"] == "pane.split" && s["request"]["params"]["pane"] == live
    });
    assert!(
        split_req.is_some(),
        "expected pane.split against live workspace pane {live}: {sent:?}"
    );
    let app = server.backend.inner.last("app");
    assert_eq!(app["method"], "action.run");
    assert_eq!(app["params"]["target"], split);
}

/// Destructive `pane_close({ pane: "current" })` must NOT fall back to closing another pane in
/// the workspace when `system.identify` stays stale; instead it returns a clear stale-current error.
#[test]
fn destructive_pane_close_never_falls_back_to_another_pane_and_explains_stale_current() {
    // test-category: guard why=destructive pane_close on stale current must never close a fallback pane
    let dead = "pane_d233e51c4c9b300b147b76ee93de642e";
    let other = "pane_e8423cdb39f1aa1d044c09d2a98a9d34";
    let backend = StaleBackend {
        inner: Fake {
            caller: Some(
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": dead, "tab": "tab_1"}),
            ),
            ..placed()
        },
        callers: RefCell::default(),
        stale_panes: vec![dead.into()],
        pane_lists: RefCell::new(
            [json!([{"id": other, "screen_id": OWN_SCREEN, "focused": true}])].into(),
        ),
        action_queue: RefCell::default(),
    };
    let mut server = Server::new(backend, None);
    let result = stale_call(&mut server, "pane_close", json!({"pane": "current"}));
    assert_eq!(result["isError"], true, "{result}");
    let sent = stale_sent_resources(&server);
    assert!(
        sent.iter().all(|s| s["request"]["params"]["pane"] != other),
        "pane_close must never close fallback pane {other}: {sent:?}"
    );
    let error = &result["structuredContent"]["error"];
    let message = error["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("current pane") && message.contains(dead) && message.contains("pane_list"),
        "{result}"
    );
    assert_eq!(error["details"]["resolved_from"], "current");
    assert_eq!(error["details"]["stale_id"], dead);
}

/// When `open` creates a new split pane and the app rejects the first `file.open` with `not_found`
/// because its snapshot hadn't caught up yet, `open` refreshes identity and retries once with the
/// same idempotency key; if both fail, it explains the newly created target instead of raw `No pane matches`.
#[test]
fn open_retries_newly_split_pane_not_found_and_annotates_persistent_failure() {
    // test-category: guard why=open must retry transient not_found on newly split pane and annotate persistent failure
    let split = "pane_d233e51c4c9b300b147b76ee93de642e";
    let not_found = json!({
        "code": "not_found",
        "message": format!("No pane matches {split}"),
        "details": {"kind": "pane", "id": split},
        "retryable": false,
    });

    // Case 1: first action.run returns not_found, retry succeeds -> no pane_close, same key.
    let healing = StaleBackend {
        inner: Fake {
            actions: file_open_actions(),
            resource_result: Some(json!({"pane": null, "pane_id": split})),
            ..placed()
        },
        callers: RefCell::default(),
        stale_panes: Vec::new(),
        pane_lists: RefCell::default(),
        action_queue: RefCell::new([Err(not_found.clone()), Ok(json!({"opened": true}))].into()),
    };
    let mut server = Server::new(healing, None);
    let result = stale_call(
        &mut server,
        "open",
        json!({"kind": "file", "path": "/tmp/audit/index.html", "where": "right", "idempotency_key": "open-heal-1"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let sent = server.backend.inner.sent.borrow();
    let runs: Vec<&Value> = sent.iter().filter(|s| s["method"] == "action.run").collect();
    assert_eq!(runs.len(), 2, "expected initial attempt + 1 retry: {runs:?}");
    assert_eq!(runs[0]["key"], runs[1]["key"], "retry must reuse the same app idempotency key");
    assert!(
        !sent.iter().any(|s| s["request"]["operation"] == "pane.close"),
        "a healed open must not close its split pane: {sent:?}"
    );
    drop(sent);

    // Case 2: both attempts return not_found -> pane is rolled back and error is actionable.
    let failing = StaleBackend {
        inner: Fake {
            actions: file_open_actions(),
            resource_result: Some(json!({"pane": null, "pane_id": split})),
            ..placed()
        },
        callers: RefCell::default(),
        stale_panes: Vec::new(),
        pane_lists: RefCell::default(),
        action_queue: RefCell::new([Err(not_found.clone()), Err(not_found)].into()),
    };
    let mut server = Server::new(failing, None);
    let result = stale_call(
        &mut server,
        "open",
        json!({"kind": "file", "path": "/tmp/audit/index.html", "where": "right"}),
    );
    assert_eq!(result["isError"], true, "{result}");
    let error = &result["structuredContent"]["error"];
    let message = error["message"].as_str().unwrap_or_default();
    assert!(
        message.contains("newly created target")
            && message.contains(split)
            && message.contains("pane_list"),
        "{result}"
    );
    assert_eq!(error["details"]["resolved_from"], "split");
    assert_eq!(error["details"]["stale_id"], split);
    assert!(
        server
            .backend
            .inner
            .sent
            .borrow()
            .iter()
            .any(|s| s["request"]["operation"] == "pane.close"),
        "persistent failure must still undo its split pane"
    );
}

/// Destructive `tab_close({ pane: "current", tab: "current" })` and `pane_close({ screen: "current",
/// pane: "current" })` must NEVER fall back to guessing another pane/screen in the workspace.
#[test]
fn destructive_nested_close_never_falls_back_to_workspace_list() {
    // test-category: guard why=allowlist must block workspace fallback for tab_close and screen-scoped pane_close
    let dead_pane = "pane_d233e51c4c9b300b147b76ee93de642e";
    let other_pane = "pane_e8423cdb39f1aa1d044c09d2a98a9d34";
    let backend = StaleBackend {
        inner: Fake {
            caller: Some(
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": dead_pane, "tab": "tab_1"}),
            ),
            ..placed()
        },
        callers: RefCell::default(),
        stale_panes: vec![dead_pane.into()],
        pane_lists: RefCell::new(
            [json!({"items": [{"id": other_pane, "screen_id": OWN_SCREEN, "focused": true}]})]
                .into(),
        ),
        action_queue: RefCell::default(),
    };
    let mut server = Server::new(backend, None);
    let result = stale_call(&mut server, "tab_close", json!({"pane": "current", "tab": "current"}));
    assert_eq!(result["isError"], true, "{result}");
    let sent = stale_sent_resources(&server);
    assert!(
        sent.iter().all(|s| s["request"]["params"]["pane"] != other_pane),
        "tab_close must never target fallback pane {other_pane}: {sent:?}"
    );
    assert_eq!(result["structuredContent"]["error"]["details"]["resolved_from"], "current");
}

/// `open({ where: "here" })` and `open({ where: "pane", pane: "current" })` self-heal when the
/// app initially rejects the stale `current` pane with `not_found` and a synced `identity()`
/// refresh returns the live pane; a missing-file `not_found` (`details.kind: "file"`) is never
/// misclassified or retried as a stale target.
#[test]
fn open_here_refreshes_target_on_not_found_and_ignores_file_not_found() {
    // test-category: guard why=open where:here/pane:current must update target from refreshed identity and ignore file not_found
    let dead = "pane_d233e51c4c9b300b147b76ee93de642e";
    let live = "pane_e8423cdb39f1aa1d044c09d2a98a9d34";
    let pane_not_found = json!({
        "code": "not_found",
        "message": format!("No pane matches {dead}"),
        "details": {"kind": "pane", "id": dead},
        "retryable": false,
    });
    let backend = StaleBackend {
        inner: Fake {
            actions: file_open_actions(),
            resource_result: Some(json!({"id": dead})),
            ..placed()
        },
        callers: RefCell::new(
            [
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": dead, "tab": "tab_1"}),
                json!({"agent_session": "01a249b8", "workspace": OWN_WS, "screen": OWN_SCREEN, "pane": live, "tab": "tab_1"}),
            ]
            .into(),
        ),
        stale_panes: Vec::new(),
        pane_lists: RefCell::default(),
        action_queue: RefCell::new([Err(pane_not_found), Ok(json!({"opened": true}))].into()),
    };
    let mut server = Server::new(backend, None);
    let result = stale_call(
        &mut server,
        "open",
        json!({"kind": "file", "path": "/tmp/audit/index.html", "where": "pane", "pane": "current"}),
    );
    assert_ne!(result["isError"], true, "{result}");
    let sent = server.backend.inner.sent.borrow();
    let runs: Vec<&Value> = sent.iter().filter(|s| s["method"] == "action.run").collect();
    assert_eq!(runs.len(), 2, "{runs:?}");
    assert_eq!(runs[0]["params"]["target"], dead);
    assert_eq!(runs[1]["params"]["target"], live);
    drop(sent);

    // Non-container file `not_found` must NOT be retried or rewritten as a stale pane target.
    let file_missing = json!({
        "code": "not_found",
        "message": "No file matches /nope/missing.html",
        "details": {"kind": "file", "path": "/nope/missing.html"},
        "retryable": false,
    });
    let backend = StaleBackend {
        inner: Fake {
            actions: file_open_actions(),
            resource_result: Some(json!({"id": live})),
            ..placed()
        },
        callers: RefCell::default(),
        stale_panes: Vec::new(),
        pane_lists: RefCell::default(),
        action_queue: RefCell::new([Err(file_missing)].into()),
    };
    let mut server = Server::new(backend, None);
    let result = stale_call(
        &mut server,
        "open",
        json!({"kind": "file", "path": "/nope/missing.html", "where": "here"}),
    );
    assert_eq!(result["isError"], true, "{result}");
    let runs: Vec<Value> = server
        .backend
        .inner
        .sent
        .borrow()
        .iter()
        .filter(|s| s["method"] == "action.run")
        .cloned()
        .collect();
    assert_eq!(runs.len(), 1, "file not_found must not trigger stale-target retry: {runs:?}");
    assert_eq!(
        result["structuredContent"]["error"]["message"],
        "No file matches /nope/missing.html"
    );
}
