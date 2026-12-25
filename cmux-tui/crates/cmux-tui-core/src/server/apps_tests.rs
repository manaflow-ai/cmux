use super::*;
use crate::SurfaceOptions;
use crate::server::{BoundedOutbound, ClientTransport, QueuedSink};

/// A local connection with `kind`, bound to an agent when `agent`.
fn connection(mux: &Arc<Mux>, kind: Option<&str>, agent: bool) -> (u64, Arc<BoundedOutbound>) {
    let outbound = Arc::new(BoundedOutbound::default());
    let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
    let client = mux.control_clients().register(ClientTransport::Unix, writer);
    mux.control_clients().state.lock().unwrap().clients.get_mut(&client).unwrap().kind =
        kind.map(str::to_string);
    if agent {
        mux.bind_conversation_principal(client, "agent:test".to_string()).unwrap();
    }
    (client, outbound)
}

/// Sends `request` on `client` and returns the reply's error code
/// (`None` when the reply is ok).
fn error_code(
    mux: &Arc<Mux>,
    client: u64,
    outbound: &BoundedOutbound,
    request: Value,
) -> Option<String> {
    let writer = mux.control_clients().state.lock().unwrap().clients[&client].writer.clone();
    assert_eq!(try_handle(mux, client, &request.to_string(), &writer), Some(true));
    let reply: Value = serde_json::from_str(&outbound.try_pop().expect("reply")).unwrap();
    reply["error_code"].as_str().map(str::to_string)
}

fn install(origin: &str) -> Value {
    json!({ "id": 1, "cmd": "apps-set", "origin": origin, "idempotency_key": "k1", "app": "cmux/demo", "installed": true })
}

fn grant(origin: &str) -> Value {
    json!({ "id": 2, "cmd": "apps-set", "origin": origin, "idempotency_key": "k2", "app": "cmux/demo", "grant": { "scope": "workspace:write", "granted": true } })
}

const FORBIDDEN: Option<&str> = Some("apps.origin_forbidden");
/// Gate A2 on apps-set (request-origin.md): not a verified app.
const NOT_VERIFIED: Option<&str> = Some("origin.forbidden");

/// Makes `client` a verified cmux app connection (what P8's proof sets).
fn verify(mux: &Arc<Mux>, client: u64) {
    crate::server::origin_gate::set_role_for_test(mux, client, "main");
    crate::server::origin_gate::set_verified_app_for_test(mux, client, true);
}

#[test]
fn apps_set_needs_the_verified_app_and_origin_user_needs_no_agent() {
    let mux = Mux::new_for_test("apps-origin-gate", SurfaceOptions::default());
    // An agent connection is refused even when it is a verified app.
    let (agent, agent_out) = connection(&mux, Some("app"), true);
    for request in [install("user"), grant("user")] {
        assert_eq!(error_code(&mux, agent, &agent_out, request).as_deref(), NOT_VERIFIED);
    }
    // A local client that is not the app is refused too.
    let (cli, cli_out) = connection(&mux, Some("cli"), false);
    for request in [install("user"), grant("user")] {
        assert_eq!(error_code(&mux, cli, &cli_out, request).as_deref(), NOT_VERIFIED);
    }
    // A self-declared kind app is not the verified app.
    let (declared, declared_out) = connection(&mux, Some("app"), false);
    for request in [install("user"), grant("user")] {
        assert_eq!(error_code(&mux, declared, &declared_out, request).as_deref(), NOT_VERIFIED);
    }
    // The verified app passes both gates (the request then reaches the
    // supervisor, or apps.unavailable in a daemon without an app host).
    let (app, app_out) = connection(&mux, Some("app"), false);
    verify(&mux, app);
    for request in [install("user"), grant("user")] {
        let code = error_code(&mux, app, &app_out, request);
        assert!(code.as_deref() != FORBIDDEN && code.as_deref() != NOT_VERIFIED, "{code:?}");
    }
    // A verified connection that is bound to an agent still cannot act
    // with origin user.
    let (agent_app, agent_app_out) = connection(&mux, Some("app"), true);
    verify(&mux, agent_app);
    for request in [install("user"), grant("user")] {
        assert_eq!(error_code(&mux, agent_app, &agent_app_out, request).as_deref(), FORBIDDEN);
    }
}

/// Safe mode on the wire: leaving needs origin user, which only the
/// verified app may claim; launches come from the verified app only.
#[test]
fn safe_mode_leaving_and_launch_reports_need_the_verified_app() {
    let mux = Mux::new_for_test("apps-safe-mode-gate", SurfaceOptions::default());
    let leave = || json!({"id": 1, "cmd": "apps-safe-mode", "origin": "user", "op": "safe_mode.set", "args": {"on": false}});
    let began = |origin: &str| json!({"id": 2, "cmd": "apps-safe-mode", "origin": origin, "op": "safe_mode.launch_began"});
    let settled = || json!({"id": 3, "cmd": "apps-safe-mode", "op": "safe_mode.launch_settled", "args": {"reason": "quit"}});
    let (cli, cli_out) = connection(&mux, Some("cli"), false);
    assert_eq!(error_code(&mux, cli, &cli_out, leave()).as_deref(), NOT_VERIFIED);
    assert_eq!(error_code(&mux, cli, &cli_out, began("cli")).as_deref(), FORBIDDEN);
    assert_eq!(error_code(&mux, cli, &cli_out, settled()).as_deref(), FORBIDDEN);
    let (agent_app, agent_out) = connection(&mux, Some("app"), true);
    verify(&mux, agent_app);
    assert_eq!(error_code(&mux, agent_app, &agent_out, began("cli")).as_deref(), FORBIDDEN);
    // The verified app passes the gates (then the supervisor, or
    // apps.unavailable in a daemon without an app host).
    let (app, app_out) = connection(&mux, Some("app"), false);
    verify(&mux, app);
    for request in [leave(), began("user"), settled()] {
        let code = error_code(&mux, app, &app_out, request);
        assert!(code.as_deref() != FORBIDDEN && code.as_deref() != NOT_VERIFIED, "{code:?}");
    }
}

/// A web pane's call runs with its app's grant, so only the verified app
/// that hosts the page may send one: a CLI or agent connection cannot
/// borrow an extension's scopes through `apps-page-call`.
#[test]
fn page_calls_need_the_verified_app_connection() {
    let mux = Mux::new_for_test("apps-page-call-gate", SurfaceOptions::default());
    let call = || json!({"id": 1, "cmd": "apps-page-call", "app": "local/web", "page": "p1", "message": "{\"id\":\"1\",\"op\":\"workspace.list\"}"});
    let (cli, cli_out) = connection(&mux, Some("cli"), false);
    assert_eq!(error_code(&mux, cli, &cli_out, call()).as_deref(), FORBIDDEN);
    let (declared, declared_out) = connection(&mux, Some("app"), false);
    assert_eq!(error_code(&mux, declared, &declared_out, call()).as_deref(), FORBIDDEN);
    let (agent_app, agent_out) = connection(&mux, Some("app"), true);
    verify(&mux, agent_app);
    assert_eq!(error_code(&mux, agent_app, &agent_out, call()).as_deref(), FORBIDDEN);
    let (app, app_out) = connection(&mux, Some("app"), false);
    verify(&mux, app);
    let code = error_code(&mux, app, &app_out, call());
    assert!(code.as_deref() != FORBIDDEN && code.as_deref() != NOT_VERIFIED, "{code:?}");
}

/// `apps-capabilities` answers the capability manifest on any local
/// connection, with no app host: every op row, the never list, the API
/// version and the typed global; `op` asks for one row.
#[test]
fn capabilities_answer_the_manifest_without_an_app_host() {
    let mux = Mux::new_for_test("apps-capabilities", SurfaceOptions::default());
    let (cli, out) = connection(&mux, Some("cli"), false);
    let writer = mux.control_clients().state.lock().unwrap().clients[&cli].writer.clone();
    let ask = |request: Value| -> Value {
        assert_eq!(try_handle(&mux, cli, &request.to_string(), &writer), Some(true));
        serde_json::from_str(&out.try_pop().expect("reply")).unwrap()
    };
    let all = ask(json!({"id": 1, "cmd": "apps-capabilities"}));
    assert_eq!(all["ok"], true, "{all}");
    let table = cmux_app_manifest::Capabilities::get();
    assert_eq!(all["data"]["apiVersion"], table.api_version.as_str());
    assert_eq!(all["data"]["types"], cmux_app_manifest::capabilities::APP_TYPES.get());
    assert_eq!(all["data"]["ops"].as_array().map(Vec::len), Some(table.ops().count()));
    let one = ask(json!({"id": 2, "cmd": "apps-capabilities", "op": "workspace.list"}));
    assert_eq!(one["data"]["ops"][0]["scope"], "workspace:read", "{one}");
    let brief = ask(json!({"id": 4, "cmd": "apps-capabilities", "brief": true}));
    assert_eq!(
        brief["data"]["typesDigest"],
        cmux_app_manifest::capabilities::types_digest(),
        "{brief}"
    );
    assert!(brief["data"].get("types").is_none(), "{brief}");
    let unknown = ask(json!({"id": 3, "cmd": "apps-capabilities", "op": "made.up"}));
    assert_eq!(unknown["error_code"], "apps.op.unknown", "{unknown}");
}

/// `user_origin_allowed` (the `client-hello` field) matches the door:
/// only the verified app that is not bound to an agent.
#[test]
fn user_origin_allowed_matches_the_apps_door() {
    let mux = Mux::new_for_test("apps-user-origin-allowed", SurfaceOptions::default());
    let (cli, _cli_out) = connection(&mux, Some("app"), false);
    assert!(!user_origin_allowed(&mux, cli));
    let (app, _app_out) = connection(&mux, Some("app"), false);
    verify(&mux, app);
    assert!(user_origin_allowed(&mux, app));
    let (agent_app, _agent_app_out) = connection(&mux, Some("app"), true);
    verify(&mux, agent_app);
    assert!(!user_origin_allowed(&mux, agent_app));
}

/// P8 3b-2: kind `app` is a self-declared label. Provider registration
/// counts only the verified app, never a declared kind or a page relay.
#[test]
fn only_the_verified_app_is_the_hosting_app_for_providers() {
    let mux = Mux::new_for_test("apps-provider-claim", SurfaceOptions::default());
    let (declared, _declared_out) = connection(&mux, Some("app"), false);
    assert!(!claim_for(&mux, declared).verified_app);
    let (relay, _relay_out) = connection(&mux, Some("app"), false);
    crate::server::origin_gate::set_role_for_test(&mux, relay, "page_relay");
    crate::server::origin_gate::set_verified_app_for_test(&mux, relay, true);
    assert!(!claim_for(&mux, relay).verified_app);
    let (app, _app_out) = connection(&mux, None, false);
    verify(&mux, app);
    assert!(claim_for(&mux, app).verified_app);
}

#[test]
fn cmux_next_agent_inventory_invalidation_requires_a_verified_non_agent_local_connection() {
    let mux = Mux::new_for_test("inventory-provider-claim", SurfaceOptions::default());
    let frame = || json!({"id":1,"cmd":"apps-agent-inventory-changed","demand_sequence":u64::MAX});
    let (declared, out) = connection(&mux, Some("app"), false);
    assert_eq!(
        error_code(&mux, declared, &out, frame()).as_deref(),
        Some("apps.provider.forbidden")
    );
    let (agent, out) = connection(&mux, Some("app"), true);
    verify(&mux, agent);
    assert_eq!(error_code(&mux, agent, &out, frame()).as_deref(), Some("apps.provider.forbidden"));
    for transport in [ClientTransport::WebSocket, ClientTransport::Remote] {
        let outbound = Arc::new(BoundedOutbound::default());
        let writer = MessageWriter::new(QueuedSink { outbound: outbound.clone(), control: None });
        let client = mux.control_clients().register(transport, writer);
        verify(&mux, client);
        assert_eq!(error_code(&mux, client, &outbound, frame()).as_deref(), Some("apps.local"));
    }
    let (relay, out) = connection(&mux, Some("app"), false);
    crate::server::origin_gate::set_role_for_test(&mux, relay, "page_relay");
    crate::server::origin_gate::set_verified_app_for_test(&mux, relay, true);
    assert_eq!(error_code(&mux, relay, &out, frame()).as_deref(), Some("apps.provider.forbidden"));
}

#[test]
fn cmux_next_agent_inventory_invalidation_rejects_payloads_selectors_and_malformed_sequences() {
    let mux = Mux::new_for_test("inventory-provider-frame", SurfaceOptions::default());
    let (client, out) = connection(&mux, Some("app"), false);
    for key in
        ["origin", "machine", "expected_machine_id", "event", "stream", "clis", "command", "params"]
    {
        let mut frame = json!({"id":1,"cmd":"apps-agent-inventory-changed","demand_sequence":1});
        frame[key] = json!("untrusted");
        assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("bad-request"));
    }
    for sequence in [
        Value::Null,
        json!(true),
        json!(-1),
        json!(1.5),
        json!("1"),
        serde_json::from_str("18446744073709551616").unwrap(),
    ] {
        let frame = json!({"id":1,"cmd":"apps-agent-inventory-changed","demand_sequence":sequence});
        assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("bad-request"));
    }
    assert_eq!(
        error_code(&mux, client, &out, json!({"id":1,"cmd":"apps-agent-inventory-changed"}))
            .as_deref(),
        Some("bad-request")
    );
    // The full UInt64 range is parsed exactly before the authority gate.
    let frame = json!({"id":1,"cmd":"apps-agent-inventory-changed","demand_sequence":u64::MAX});
    assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("apps.provider.forbidden"));
}

#[test]
fn cmux_next_provider_changed_frame_names_only_its_family() {
    let mux = Mux::new_for_test("provider-changed-frame", SurfaceOptions::default());
    let (client, out) = connection(&mux, Some("app"), false);
    for key in ["stream", "event", "body", "demand_sequence", "origin"] {
        let mut frame = json!({"id":1,"cmd":"apps-provider-changed","family":"agent_chat"});
        frame[key] = json!("untrusted");
        assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("bad-request"));
    }
    for family in [Value::Null, json!(1), json!(["agent_chat"])] {
        let frame = json!({"id":1,"cmd":"apps-provider-changed","family":family});
        assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("bad-request"));
    }
    let frame = json!({"id":1,"cmd":"apps-provider-changed"});
    assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("bad-request"));
    // A well-formed frame from a connection that is not the verified app stops at the gate.
    let frame = json!({"id":1,"cmd":"apps-provider-changed","family":"agent_chat"});
    assert_eq!(error_code(&mux, client, &out, frame).as_deref(), Some("apps.provider.forbidden"));
}

#[test]
fn hiding_needs_the_verified_app_and_listing_does_not() {
    let mux = Mux::new_for_test("apps-origin-other", SurfaceOptions::default());
    let hide = |origin: &str| json!({ "id": 3, "cmd": "apps-set", "origin": origin, "idempotency_key": format!("h-{origin}"), "app": "cmux/demo", "hidden": true });
    // apps-set changes apps, so an agent connection cannot hide either
    // (Gate A2 on every apps-set change).
    let (agent, out) = connection(&mux, None, true);
    for origin in ["cli", "script", "mcp"] {
        assert_eq!(error_code(&mux, agent, &out, hide(origin)).as_deref(), NOT_VERIFIED);
    }
    let list = json!({ "id": 4, "cmd": "apps-list" });
    assert_ne!(error_code(&mux, agent, &out, list).as_deref(), NOT_VERIFIED);
    // The verified app hides with any origin.
    let (app, app_out) = connection(&mux, Some("app"), false);
    verify(&mux, app);
    for origin in ["cli", "script", "mcp"] {
        let code = error_code(&mux, app, &app_out, hide(origin));
        assert!(code.as_deref() != FORBIDDEN && code.as_deref() != NOT_VERIFIED, "{code:?}");
    }
}

fn parse(value: Value) -> Request {
    serde_json::from_value(value).expect("request")
}

#[test]
fn requests_parse_with_origin_defaulting_to_cli() {
    let list = parse(json!({ "id": 1, "cmd": "apps-list" }));
    assert!(matches!(list.command, Command::List) && list.origin == crate::apps::Origin::Cli);
    let set = parse(
        json!({ "id": 2, "cmd": "apps-set", "origin": "user", "idempotency_key": "k", "app": "cmux/a", "hidden": true, "grant": { "scope": "agent:read", "granted": true } }),
    );
    assert_eq!(set.origin, crate::apps::Origin::User);
    assert!(matches!(
        set.command,
        Command::Set { hidden: Some(true), grant: Some(GrantParam { granted: true, .. }), .. }
    ));
    let mount = parse(
        json!({ "cmd": "apps-mount", "app": "cmux/a", "interface": "cmux.section/1", "mount_id": "m", "context": { "preview": true } }),
    );
    assert!(
        matches!(mount.command, Command::Mount { ref context, .. } if context["preview"] == true)
    );
    assert!(
        serde_json::from_value::<Request>(json!({ "cmd": "apps-set", "app": "cmux/a" })).is_err(),
        "apps-set needs an idempotency key"
    );
    let register = parse(json!({ "cmd": "apps-provider-register", "families": ["fs", "action"] }));
    assert!(
        matches!(register.command, Command::ProviderRegister { ref families, inventory_watch: false } if families.len() == 2)
    );
    let result = parse(
        json!({ "cmd": "apps-provider-result", "request_id": 4, "ok": false, "body": { "code": "x" } }),
    );
    assert!(matches!(result.command, Command::ProviderResult { request_id: 4, ok: false, .. }));
}

#[test]
fn error_replies_carry_details_and_retryable() {
    let mux = Mux::new_for_test("apps-error-details", SurfaceOptions::default());
    let (client, outbound) = connection(&mux, Some("app"), false);
    let writer = mux.control_clients().state.lock().unwrap().clients[&client].writer.clone();
    let mut error = crate::apps::ApiError::new("cmux.cloud.not_found", "no such machine");
    error.details = Some(json!({ "status": 404, "upstream_code": "vm_not_found" }));
    error.retryable = true;
    assert!(reply(&writer, Some(json!(7)), Err(error)));
    let sent: Value = serde_json::from_str(&outbound.try_pop().unwrap()).unwrap();
    assert_eq!(
        sent,
        json!({ "id": 7, "ok": false, "error": "no such machine", "error_code": "cmux.cloud.not_found",
            "error_details": { "status": 404, "upstream_code": "vm_not_found" }, "retryable": true })
    );
    // Without details the reply still says whether a retry may help.
    assert!(reply(&writer, Some(json!(8)), Err(crate::apps::ApiError::new("apps.unknown", "no"))));
    let plain: Value = serde_json::from_str(&outbound.try_pop().unwrap()).unwrap();
    assert_eq!((plain.get("error_details"), plain["retryable"].clone()), (None, json!(false)));
}

/// The CLI's Ctrl-C (spec/cli.md "apps run"): `cancel-request` on the
/// connection that sent the `apps-run` reaches the apps door and is
/// answered `{}`, also when no such run exists (an unknown or answered
/// request changes nothing).
#[test]
fn a_cancel_request_is_answered_on_the_apps_door() {
    let mux = Mux::new_for_test("apps-cancel-request", SurfaceOptions::default());
    let (cli, out) = connection(&mux, Some("cli"), false);
    let writer = mux.control_clients().state.lock().unwrap().clients[&cli].writer.clone();
    let cancel =
        json!({ "id": "cancel-request-1", "cmd": "cancel-request", "target": "apps-run-1" });
    assert_eq!(try_handle(&mux, cli, &cancel.to_string(), &writer), Some(true));
    let reply: Value = serde_json::from_str(&out.try_pop().expect("reply")).unwrap();
    assert_eq!(
        (reply["id"].clone(), reply["ok"].clone(), reply["data"].clone()),
        (json!("cancel-request-1"), json!(true), json!({}))
    );
    // Without a target the frame is a bad request, not silence.
    let bad = json!({ "id": 2, "cmd": "cancel-request" });
    assert_eq!(try_handle(&mux, cli, &bad.to_string(), &writer), Some(true));
    let reply: Value = serde_json::from_str(&out.try_pop().expect("reply")).unwrap();
    assert_eq!(reply["error_code"], "bad-request");
}

/// `identify` advertises cancel-request-v1 exactly when it advertises
/// apps-v1: the frame cancels `apps-run` requests, so a daemon without
/// an app host does not offer it (the CLI then closes the connection).
#[test]
fn cancel_request_is_advertised_with_the_app_host() {
    assert_eq!(
        crate::apps::advertised_with(true),
        vec![crate::apps::CAPABILITY, crate::apps::CANCEL_REQUEST_CAPABILITY]
    );
    assert!(crate::apps::advertised_with(false).is_empty());
    assert_eq!(crate::apps::CANCEL_REQUEST_CAPABILITY, "cancel-request-v1");
}

#[test]
fn a_client_open_token_is_not_part_of_an_apps_run_request() {
    // The supervisor alone mints open tokens; a client's top-level one is
    // not a field of the request, so it is dropped while parsing.
    let run = parse(
        json!({ "id": 5, "cmd": "apps-run", "origin": "user", "app": "cmux/a", "op": "a.go", "open_token": "forged", "args": {} }),
    );
    let Command::Run { args, .. } = run.command else { panic!("apps-run") };
    assert_eq!(args, json!({}));
}

#[test]
fn the_app_supervisor_starts_off_the_daemon_startup_path() {
    // The job stands in for building the supervisor; it blocks until
    // released, and the caller must already have returned.
    let (release, wait) = std::sync::mpsc::channel::<()>();
    let (done, finished) = std::sync::mpsc::channel::<()>();
    let handle = spawn_off_startup(move || {
        wait.recv().unwrap();
        done.send(()).unwrap();
    })
    .unwrap();
    assert!(finished.try_recv().is_err(), "the caller returned while the start still runs");
    release.send(()).unwrap();
    handle.join().unwrap();
    assert!(finished.try_recv().is_ok());
    // Without an app host (no apps-v1) nothing starts and nothing blocks.
    let mux = Mux::new_for_test("apps-start-off-path", SurfaceOptions::default());
    start_apps_when_ready(&mux);
}

/// A Cloud machine deleted through `apps-run` leaves the machine list now: this machine's acpmux
/// is told, once the delete is answered as done. A failed delete and any other op tell it nothing,
/// and an acpmux that is not running is no error.
#[test]
fn a_deleted_cloud_machine_is_told_to_acpmux() {
    use std::io::{BufRead, BufReader, Write};
    let dir = cmux_unix_socket::short_test_dir("clouddel");
    let socket = dir.path().join("acpmux.sock");
    assert!(!tell_cloud_deleted(&socket), "nothing listens");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let (heard, asked) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for stream in listener.incoming().map_while(Result::ok) {
            let mut writer = stream.try_clone().unwrap();
            for line in BufReader::new(stream).lines().map_while(Result::ok) {
                let request: Value = serde_json::from_str(&line).unwrap();
                if request["method"] != "initialize" {
                    heard.send((request["method"].clone(), request["params"].clone())).unwrap();
                }
                let reply = json!({"jsonrpc": "2.0", "id": request["id"], "result": {}});
                let _ = writeln!(writer, "{reply}");
            }
        }
    });
    let run = |op: &str, result: Result<Value, crate::apps::ApiError>| {
        let (answer, answered) = std::sync::mpsc::channel();
        let done = move |result: Result<Value, _>| answer.send(result.is_ok()).unwrap();
        cloud_delete_told(op, Some(socket.clone()), done)(result);
        answered.try_recv().expect("answered before acpmux is told")
    };
    let failed = crate::apps::ApiError::new("operation.failed", "no".to_owned());
    assert!(!run("cloud.machine.delete", Err(failed)));
    assert!(run("cloud.machine.pause", Ok(json!({}))));
    assert!(run("cloud.machine.delete", Ok(json!({"deleted": true}))));
    let told = asked.recv_timeout(std::time::Duration::from_secs(10)).expect("told");
    assert_eq!(told, (json!("_acpmux/peer_remove"), json!({"cloudDeleted": true})));
    let more = asked.recv_timeout(std::time::Duration::from_millis(300));
    assert!(more.is_err(), "only the delete that was done: {more:?}");
}
