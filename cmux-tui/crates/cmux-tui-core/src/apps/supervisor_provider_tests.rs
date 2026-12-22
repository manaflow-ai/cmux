//! Supervisor tests of the provider channel (app-op-routing.md, APP-R1).

use super::*;

pub(super) const PROVIDER: u64 = 9;
const APP: super::super::provider::ProviderClaim =
    super::super::provider::ProviderClaim { agent: false, verified_app: true };

/// Registers a provider connection and returns its event stream.
pub(super) fn provider(f: &Fixture, families: &[&str]) -> Receiver<Value> {
    let (tx, rx) = channel();
    let tx = Mutex::new(tx);
    f.supervisor.register_client(
        PROVIDER,
        Arc::new(move |v: &Value| tx.lock().unwrap().send(v.clone()).is_ok()),
    );
    f.supervisor
        .register_provider(PROVIDER, APP, families.iter().map(|s| s.to_string()).collect())
        .unwrap();
    rx
}

pub(super) fn next_request(rx: &Receiver<Value>) -> Value {
    loop {
        let event = rx.recv_timeout(Duration::from_secs(10)).expect("provider request");
        if event["event"] == "apps-provider-request" {
            return event;
        }
    }
}

#[test]
fn provider_calls_carry_the_stamped_actor_and_answer_the_app() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["action"]);
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({ "op": "action.run", "params": { "id": "newWindow" } }),
            true,
        )
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(
        (
            request["app"].clone(),
            request["actor"].clone(),
            request["origin"].clone(),
            request["op"].clone()
        ),
        (
            json!("cmux/demo"),
            json!({
                "kind": "app",
                "id": "cmux/demo",
                "host": crate::machine_name::machine_name(),
                "version": "1.0.0",
                "on_behalf_of": { "kind": "user", "id": "user_local" }
            }),
            json!("user"),
            json!("action.run")
        )
    );
    assert!(request["idempotency_key"].as_str().is_some_and(|k| k.starts_with("app:cmux/demo:")));
    let id = request["request_id"].as_u64().unwrap();
    // Only the connection the call went to may answer it.
    assert_eq!(
        f.supervisor.provider_result(CLIENT, id, true, json!({ "value": 1 })).unwrap_err().code,
        "apps.provider.unknown"
    );
    f.supervisor.provider_result(PROVIDER, id, true, json!({ "value": "opened" })).unwrap();
    let update =
        f.wait("call result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(
        update["ops"][0]["props"]["result"],
        json!({ "ok": true, "body": { "value": "opened" } })
    );
}

#[test]
fn cmux_next_agent_cli_list_routes_a_scoped_read_to_the_verified_provider() {
    let root = temp_dir();
    write_app(
        &root.0.join("bundled"),
        "demo",
        "cmux/demo",
        json!({"agent_cli:read":"cached inventory"}),
    );
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["agent_cli"]);
    let selected = "machine_00000000000000000000000000000002";
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"agent_cli.list", "params":{"machine":selected,"check_latest":false}}),
            false,
        )
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["op"], "agent_cli.list");
    assert_eq!(request["origin"], "script");
    assert_eq!(request["app"], "cmux/demo");
    assert_eq!(request["params"], json!({"machine":selected,"check_latest":false}));
    assert!(request["idempotency_key"].is_null(), "a read must not get a mutation key");
    let value = json!({"machine":selected,"cached":true,"complete":false,"clis":[]});
    f.supervisor
        .provider_result(
            PROVIDER,
            request["request_id"].as_u64().unwrap(),
            true,
            json!({"value":value}),
        )
        .unwrap();
    let update =
        f.wait("inventory result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(update["ops"][0]["props"]["result"], json!({"ok":true,"body":{"value":value}}));
    assert!(f.router.calls.lock().unwrap().is_empty());
}

/// The Agent Memory app's search reaches the Mac's agent memory index:
/// `memory` is a provider family (registering it beside the others keeps
/// them), and `memory.search` needs only `memory:read`.
#[test]
fn cmux_next_memory_search_routes_a_scoped_read_to_the_verified_provider() {
    let root = temp_dir();
    write_app(&root.0.join("bundled"), "demo", "cmux/demo", json!({"memory:read":"search memory"}));
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["agent_cli", "memory"]);
    let params = json!({"roots":["root_home"],"query":"deploy key","limit":5});
    f.supervisor
        .dispatch(CLIENT, "m1", "n1", "tap", json!({"op":"memory.search", "params":params}), false)
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["op"], "memory.search");
    assert_eq!(request["params"], params);
    assert!(request["idempotency_key"].is_null(), "a read must not get a mutation key");
    let value =
        json!({"hits":[{"root":"agent-memory","path":"notes","line":0,"text":"[deploy] key"}]});
    f.supervisor
        .provider_result(
            PROVIDER,
            request["request_id"].as_u64().unwrap(),
            true,
            json!({"value":value}),
        )
        .unwrap();
    let update =
        f.wait("search result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(update["ops"][0]["props"]["result"], json!({"ok":true,"body":{"value":value}}));
}

/// `cmux.toast(...)` reaches the Mac's toast presenter: `toast` is a provider
/// family (registering it beside the others keeps them), and `toast.show`
/// needs no grant, so an app that asked for no scope can still call it.
#[test]
fn a_toast_routes_to_the_provider_for_an_app_with_no_scopes() {
    let root = temp_dir();
    write_app(&root.0.join("bundled"), "demo", "cmux/demo", json!({}));
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["agent_cli", "memory", "toast"]);
    let params = json!({"title":"Focus for 25 minutes"});
    f.supervisor
        .dispatch(CLIENT, "m1", "n1", "tap", json!({"op":"toast.show", "params":params}), false)
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["op"], "toast.show");
    assert_eq!(request["params"], params);
}

/// Reader mode and link hints reach the Mac app's browser tabs, which the
/// daemon cannot script (`browser_rendered_by_app`): `page` is a provider
/// family. `page.read` needs only `page:read`; `page.hints` and
/// `page.follow` need `page:write` (grants.rs) and a gesture, and carry a
/// mutation key.
#[test]
fn page_ops_route_to_the_provider_with_their_scopes_and_hints_need_a_gesture() {
    let root = temp_dir();
    write_app(
        &root.0.join("bundled"),
        "demo",
        "cmux/demo",
        json!({"page:read":"read the page","page:write":"draw link hints"}),
    );
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["toast", "page"]);

    // A read: no gesture, no mutation key.
    f.supervisor
        .dispatch(CLIENT, "m1", "n1", "tap", json!({"op":"page.read", "params":{}}), false)
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(
        (request["op"].clone(), request["origin"].clone()),
        (json!("page.read"), json!("script"))
    );
    assert!(request["idempotency_key"].is_null(), "a read must not get a mutation key");
    let value = json!({"tab":"tab_1","url":"https://example.com/","title":"Example",
        "article":{"title":"Example","byline":null,"site":null,"blocks":[]},"links":[]});
    f.supervisor
        .provider_result(
            PROVIDER,
            request["request_id"].as_u64().unwrap(),
            true,
            json!({"value":value}),
        )
        .unwrap();
    let update =
        f.wait("read result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(update["ops"][0]["props"]["result"], json!({"ok":true,"body":{"value":value}}));

    // Hints without a gesture never reach the provider.
    let refused = f.call("m1", "page.hints", json!({"action":"show"}), false);
    assert_eq!(refused["body"]["code"], "gesture.required", "{refused}");
    let refused = f.call("m1", "page.follow", json!({"label":"sa"}), false);
    assert_eq!(refused["body"]["code"], "gesture.required", "{refused}");

    // With a gesture they route as the user's mutation.
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"page.hints", "params":{"action":"show"}}),
            true,
        )
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["op"], "page.hints");
    assert_eq!(request["origin"], "user");
    assert_eq!(request["params"], json!({"action":"show"}));
    assert!(request["idempotency_key"].as_str().is_some_and(|k| k.starts_with("app:cmux/demo:")));
}

#[test]
fn no_provider_fails_at_once_and_a_provider_leaving_fails_its_pending_calls() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let started = Instant::now();
    let missing = f.call("m1", "action.run", json!({ "id": "newWindow" }), true);
    assert_eq!(missing["body"]["code"], "provider.unavailable");
    assert!(
        started.elapsed() < Duration::from_millis(400),
        "no wait for a provider that is not there"
    );
    let rx = provider(&f, &["action"]);
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({ "op": "action.run", "params": { "id": "newWindow" } }),
            true,
        )
        .unwrap();
    next_request(&rx);
    f.supervisor.disconnect(PROVIDER);
    let update =
        f.wait("call result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    let body = update["ops"][0]["props"]["result"]["body"].clone();
    assert_eq!(
        (body["code"].clone(), body["retryable"].clone(), body["details"]["family"].clone()),
        (json!("provider.unavailable"), json!(true), json!("action"))
    );
    // The family went with the connection.
    assert_eq!(
        f.call("m1", "action.run", json!({ "id": "newWindow" }), true)["body"]["code"],
        "provider.unavailable"
    );
}

#[test]
fn a_provider_that_does_not_answer_times_out_and_is_told() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["action"]);
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({ "op": "action.run", "params": { "id": "newWindow" } }),
            true,
        )
        .unwrap();
    let id = next_request(&rx)["request_id"].clone();
    let update = f.wait("timeout", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(update["ops"][0]["props"]["result"]["body"]["details"]["reason"], "timeout");
    let cancel = rx.recv_timeout(Duration::from_secs(5)).unwrap();
    assert_eq!(
        (cancel["event"].clone(), cancel["request_id"].clone()),
        (json!("apps-provider-cancel"), id)
    );
    assert_eq!(
        f.supervisor.register_provider(PROVIDER, APP, vec!["shell".into()]).unwrap_err().code,
        "bad-request"
    );
}

#[test]
fn a_live_provider_cannot_be_taken_over() {
    let f = fixture();
    let _rx = provider(&f, &["action"]);
    let thief = 10;
    f.supervisor.register_client(thief, Arc::new(|_: &Value| true));
    assert_eq!(
        f.supervisor.register_provider(thief, APP, vec!["action".into()]).unwrap_err().code,
        "apps.provider.taken"
    );
    // The holder may register again; after it leaves the family is free.
    f.supervisor.register_provider(PROVIDER, APP, vec!["action".into(), "fs".into()]).unwrap();
    f.supervisor.disconnect(PROVIDER);
    f.supervisor.register_provider(thief, APP, vec!["action".into()]).unwrap();
}

#[test]
fn routed_params_are_bounded_and_integration_methods_are_explicit() {
    let f = fixture();
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["action", "integration"]);
    let big = "x".repeat(70 * 1024);
    let refused =
        f.call("m1", "action.run", json!({ "id": "newWindow", "args": { "blob": big } }), true);
    assert_eq!(refused["body"]["code"], "validation.invalid");
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({ "op": "integration.request", "params": { "provider": "github", "path": "/user" } }),
            false,
        )
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["params"]["method"], "GET", "the read grant's method reaches the provider");
}

#[test]
fn the_idle_stop_waits_for_a_provider_call_in_flight() {
    let f = fixture_with(&[], Duration::from_millis(50), temp_dir());
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["action"]);
    let tap = json!({ "op": "action.run", "params": { "id": "newWindow" } });
    f.supervisor.dispatch(CLIENT, "m1", "n1", "tap", tap, true).unwrap();
    let id = next_request(&rx)["request_id"].as_u64().unwrap();
    f.supervisor.unmount(CLIENT, "m1").unwrap();
    let early = Instant::now() + Duration::from_millis(200);
    while let Ok(event) = f.events.recv_timeout(early.saturating_duration_since(Instant::now())) {
        let stopped = event["event"] == "apps-host" && event["state"] == "stopped";
        assert!(!stopped, "stopped with a call in flight");
    }
    f.supervisor.provider_result(PROVIDER, id, true, json!({ "value": null })).unwrap();
    f.wait("idle stop after the answer", |e| e["event"] == "apps-host" && e["state"] == "stopped");
}

#[test]
fn only_the_cmux_app_and_never_an_agent_may_provide() {
    let f = fixture();
    f.supervisor.register_provider(PROVIDER, APP, vec!["agent_cli".into()]).unwrap();
    f.supervisor.disconnect(PROVIDER);
    let agent = super::super::provider::ProviderClaim { agent: true, verified_app: true };
    let unverified = super::super::provider::ProviderClaim { agent: false, verified_app: false };
    for claim in [agent, unverified] {
        let refused =
            f.supervisor.register_provider(PROVIDER, claim, vec!["action".into()]).unwrap_err();
        assert_eq!(refused.code, "apps.provider.forbidden", "{claim:?}");
    }
    // Nothing was registered: calls still find no provider.
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    assert_eq!(
        f.call("m1", "action.run", json!({ "id": "newWindow" }), true)["body"]["code"],
        "provider.unavailable"
    );
}

/// A media player extension reads what plays and drives it through the Mac app: `media` is a
/// provider family (registering it beside the others keeps them), `media.get` needs only
/// `media:read`, and `media.control` needs `media:control` and a tap, so no extension starts,
/// pauses or skips sound on its own.
#[test]
fn cmux_next_media_routes_reads_and_only_tapped_controls_to_the_verified_provider() {
    let root = temp_dir();
    write_app(
        &root.0.join("bundled"),
        "demo",
        "cmux/demo",
        json!({"media:read":"show what plays","media:control":"play and skip"}),
    );
    write_app(&root.0.join("bundled"), "reader", "cmux/reader", json!({"media:read":"show"}));
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install("cmux/demo");
    f.install("cmux/reader");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    f.mount("m2", "cmux/reader", "cmux.section/1", json!({}));
    let rx = provider(&f, &["agent_cli", "memory", "toast", "media"]);

    f.supervisor
        .dispatch(CLIENT, "m1", "n1", "tap", json!({"op":"media.get", "params":{}}), false)
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["op"], "media.get");
    let value = json!({"track":{"title":"Song","artist":"Band","playing":true,"rate":1,
        "position_ms":1,"can_previous":true,"can_next":true}});
    f.supervisor
        .provider_result(
            PROVIDER,
            request["request_id"].as_u64().unwrap(),
            true,
            json!({"value":value}),
        )
        .unwrap();
    let update = f.wait("media.get result", |e| {
        e["event"] == "apps-scene" && e["mount_id"] == "m1" && e["ops"][0]["op"] == "update"
    });
    assert_eq!(update["ops"][0]["props"]["result"], json!({"ok":true,"body":{"value":value}}));

    // No tap: refused before the provider sees it.
    let refused = f.call("m1", "media.control", json!({"command":"next"}), false);
    assert_eq!(refused["body"]["code"], "gesture.required", "{refused}");
    // Read only: the control scope is missing.
    let refused = f.call("m2", "media.control", json!({"command":"next"}), true);
    assert_ne!(refused["ok"], true, "{refused}");
    assert_ne!(refused["body"]["code"], "gesture.required", "{refused}");
    // A tap with the scope reaches the Mac app.
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"media.control", "params":{"command":"play_pause"}}),
            true,
        )
        .unwrap();
    let request = next_request(&rx);
    assert_eq!(request["op"], "media.control");
    assert_eq!(request["params"], json!({"command":"play_pause"}));
}

/// The Mac's calendars (`system_calendar`, EventKit on the Mac): the daemon
/// bounds and normalizes the read before the Mac app sees it, answers repeat
/// reads from its cache only once access is granted, and lets the permission
/// prompt open only from a tap.
#[test]
fn system_calendar_reads_are_bounded_cached_once_granted_and_the_prompt_needs_a_tap() {
    let root = temp_dir();
    write_app(
        &root.0.join("bundled"),
        "demo",
        "cmux/demo",
        json!({"system_calendar:read":"show your next events"}),
    );
    let f = fixture_with(&[], Duration::from_secs(60), root);
    f.install("cmux/demo");
    f.mount("m1", "cmux/demo", "cmux.section/1", json!({}));
    let rx = provider(&f, &["system_calendar"]);
    let hour = 3_600_000_i64;
    let answer = |rx: &Receiver<Value>, value: Value| {
        let request = next_request(rx);
        f.supervisor
            .provider_result(
                PROVIDER,
                request["request_id"].as_u64().unwrap(),
                true,
                json!({ "value": value }),
            )
            .unwrap();
        request
    };

    // A read of more than 31 days never reaches the Mac app.
    let refused = f.call("m1", "system_calendar.events", json!({"days":40}), false);
    assert_eq!(refused["body"]["code"], "validation.invalid", "{refused}");

    // Before the person answers macOS, the answer is not cached: the next read asks again.
    let range = json!({"days":2});
    let waiting = json!({"access":"notDetermined","events":[]});
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"system_calendar.events","params":range}),
            false,
        )
        .unwrap();
    let request = answer(&rx, waiting);
    assert_eq!(request["params"], json!({"days":2,"limit":20}), "defaults filled in");
    f.wait("first read", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");

    // The prompt needs a gesture; with one it routes as the user.
    let refused = f.call("m1", "system_calendar.request_access", json!({}), false);
    assert_eq!(refused["body"]["code"], "gesture.required", "{refused}");
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"system_calendar.request_access","params":{}}),
            true,
        )
        .unwrap();
    let request = answer(&rx, json!({"access":"granted"}));
    assert_eq!(request["origin"], "user");
    f.wait("access result", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");

    // Granted: the first read goes to the Mac, the same read again is answered from the cache.
    let events = json!({"access":"granted","events":[{"id":"e@1","title":"Standup","start":hour,
        "end":2 * hour,"allDay":false,"calendar":"Work","color":"#1badf8"}]});
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"system_calendar.events","params":range}),
            false,
        )
        .unwrap();
    answer(&rx, events.clone());
    let first =
        f.wait("granted read", |e| e["event"] == "apps-scene" && e["ops"][0]["op"] == "update");
    assert_eq!(first["ops"][0]["props"]["result"], json!({"ok":true,"body":{"value":events}}));
    let cached = f.call("m1", "system_calendar.events", range.clone(), false);
    assert_eq!(cached, json!({"ok":true,"body":{"value":events}}));
    assert!(
        rx.try_iter().all(|e| e["event"] != "apps-provider-request"),
        "a cached read never reaches the Mac app"
    );

    // EventKit says a calendar changed: the cache is dropped, so the next read reaches the Mac.
    assert_eq!(f.supervisor.provider_changed(PROVIDER, APP, "system_calendar").unwrap(), json!({}));
    f.supervisor
        .dispatch(
            CLIENT,
            "m1",
            "n1",
            "tap",
            json!({"op":"system_calendar.events","params":range}),
            false,
        )
        .unwrap();
    let request = answer(&rx, events);
    assert_eq!(request["op"], "system_calendar.events", "a change makes the next read fresh");
}
