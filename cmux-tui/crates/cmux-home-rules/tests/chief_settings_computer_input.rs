//! chief_settings.computer*: the Chief computer's keys, input queue, routes, route replies, plans and
//! act ops that `HomeChiefComputerKeys`, `HomeChiefComputerInputQueue`, `HomeChiefComputerRoute`,
//! `HomeChiefComputer` and `ChiefComputerControlClient` decided in Swift (their Swift tests' cases).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chief_settings.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

fn key(code: u16, characters: &str, bare: Option<&str>, modifiers: &[&str]) -> Value {
    let mut request =
        json!({"keyCode": code, "characters": characters, "bare": bare.unwrap_or(characters)});
    for modifier in modifiers {
        request[*modifier] = json!(true);
    }
    op("computerKeyInput", request)
}

fn typed(text: &str) -> Value {
    json!({"op": "type", "text": text})
}

fn chord(keys: &str) -> Value {
    json!({"op": "key", "keys": keys})
}

#[test]
fn keys_become_text_or_xdotool_names() {
    assert_eq!(key(0, "a", None, &[]), typed("a"));
    assert_eq!(key(0, "A", Some("a"), &["shift"]), typed("A"));
    assert_eq!(key(36, "\r", None, &[]), chord("Return"));
    assert_eq!(key(123, "\u{F702}", None, &["shift"]), chord("shift+Left"));
    assert_eq!(
        key(37, "l", Some("l"), &["command"]),
        chord("ctrl+l"),
        "Command stands for Control"
    );
    assert_eq!(key(8, "\u{3}", Some("c"), &["control"]), chord("ctrl+c"));
    assert_eq!(key(44, "÷", Some("/"), &["option"]), typed("÷"), "Option-composed text is typed");
    assert_eq!(key(37, "@", Some("l"), &["option"]), typed("@"), "@ on a German layout");
    assert_eq!(key(123, "\u{F702}", None, &["option"]), chord("alt+Left"));
    assert_eq!(key(32, "", Some("u"), &["option"]), Value::Null, "a dead key sends nothing");
    assert_eq!(key(44, "?", Some("?"), &["command", "shift"]), chord("ctrl+shift+question"));
    assert_eq!(key(18, "!", Some("!"), &["control", "shift"]), chord("ctrl+shift+exclam"));
    assert_eq!(key(37, "¬", Some("l"), &["command", "option"]), chord("ctrl+alt+l"));
    assert_eq!(key(53, "\u{1B}", None, &[]), chord("Escape"));
    assert_eq!(key(99, "\u{1}", None, &[]), chord("F3"));
    assert_eq!(key(55, "", None, &[]), Value::Null, "a bare modifier sends nothing");
    assert_eq!(key(0, "\u{200B}", None, &[]), Value::Null, "a format character is no text");
    assert_eq!(key(0, "é", Some("é"), &["command"]), Value::Null, "no keysym for é");
    assert_eq!(key(0, "A", Some("A"), &["command"]), chord("ctrl+a"), "the bare key is lowercased");
    assert_eq!(op("computerKeyInput", json!({"keyCode": 0})), Value::Null);
}

fn scroll(x: i64, y: i64, direction: &str, amount: i64) -> Value {
    json!({"op": "scroll", "x": x, "y": y, "direction": direction, "amount": amount})
}

fn click(x: i64, y: i64, button: i64, count: i64) -> Value {
    json!({"op": "click", "x": x, "y": y, "button": button, "count": count})
}

fn coalesce(last: Value, next: Value) -> Value {
    op("computerInputCoalesce", json!({"last": last, "next": next}))
}

#[test]
fn scrolls_clamp_and_queued_inputs_coalesce() {
    assert_eq!(
        op("computerInputClamp", json!({"input": scroll(1, 1, "down", 100)})),
        scroll(1, 1, "down", 30)
    );
    assert_eq!(
        op("computerInputClamp", json!({"input": scroll(1, 1, "up", 0)})),
        scroll(1, 1, "up", 1)
    );
    assert_eq!(op("computerInputClamp", json!({"input": typed("a")})), typed("a"));
    assert_eq!(
        coalesce(scroll(1, 1, "down", 5), scroll(2, 2, "down", 7)),
        scroll(2, 2, "down", 12)
    );
    assert_eq!(coalesce(scroll(2, 2, "up", 29), scroll(2, 2, "up", 29)), scroll(2, 2, "up", 30));
    assert_eq!(coalesce(scroll(2, 2, "down", 12), scroll(2, 2, "up", 1)), Value::Null);
    assert_eq!(coalesce(typed("a"), typed("b")), typed("ab"));
    assert_eq!(coalesce(typed("a"), chord("Return")), Value::Null);
    assert_eq!(
        coalesce(scroll(1, 1, "down", i64::MAX), scroll(1, 1, "down", i64::MAX)),
        scroll(1, 1, "down", 30)
    );
}

#[test]
fn a_double_click_replaces_the_click_it_grew_from() {
    assert_eq!(coalesce(click(5, 6, 1, 1), click(5, 6, 1, 2)), click(5, 6, 1, 2));
    assert_eq!(coalesce(click(9, 9, 1, 2), click(9, 9, 1, 3)), click(9, 9, 1, 3));
    assert_eq!(coalesce(click(1, 1, 1, 1), click(2, 2, 1, 2)), Value::Null, "another place");
    assert_eq!(coalesce(click(1, 1, 1, 1), click(1, 1, 1, 1)), Value::Null, "two single clicks");
    assert_eq!(coalesce(click(1, 1, 1, 1), click(1, 1, 3, 2)), Value::Null, "another button");
}

#[test]
fn input_maps_to_the_route_json() {
    let body = |input: Value| op("computerInputBody", json!({"input": input}));
    assert_eq!(
        body(click(10, 20, 3, 2)),
        json!({"op": "click", "x": 10, "y": 20, "button": "right", "count": 2})
    );
    assert_eq!(body(click(1, 1, 1, 1))["button"], json!("left"));
    assert_eq!(body(click(1, 1, 2, 1))["button"], json!("middle"));
    assert_eq!(body(json!({"op": "move", "x": 1, "y": 2})), json!({"op": "move", "x": 1, "y": 2}));
    assert_eq!(
        body(json!({"op": "drag", "fromX": 1, "fromY": 2, "toX": 3, "toY": 4})),
        json!({"op": "drag", "x": 1, "y": 2, "to_x": 3, "to_y": 4})
    );
    assert_eq!(
        body(scroll(5, 6, "down", 3)),
        json!({"op": "scroll", "x": 5, "y": 6, "direction": "down", "amount": 3})
    );
    assert_eq!(body(typed("hello")), json!({"op": "type", "text": "hello"}));
    assert_eq!(body(chord("ctrl+l")), json!({"op": "key", "keys": "ctrl+l"}));
    assert!(call("chief_settings.computerInputBody", &json!({"input": {"op": "fly"}})).is_err());
}

fn machine(input: Value) -> Option<String> {
    serde_json::from_value(op("computerMachineInput", json!({"input": input}))).unwrap()
}

/// The step after the prelude (the prelude ends `; ` before the step).
fn step(input: Value) -> String {
    let command = machine(input).expect("a command");
    assert!(
        command.starts_with("export HOME=/home/cmux PATH=/opt/cmux/current/bin:$PATH DISPLAY=:99 ")
    );
    assert!(
        command.contains("CUA_PICK='import json,os,sys\nws=[w for w in"),
        "the picker's lines stay lines"
    );
    let (_, step) = command
        .rsplit_once("echo 'Chrome showed no new window in 8 s' >&2; return 1; }; ")
        .expect("prelude");
    step.to_owned()
}

#[test]
fn a_cloud_machine_runs_each_input_as_its_desktop_step() {
    assert_eq!(machine(json!({"op": "move", "x": 1, "y": 2})), None, "a bare move does nothing");
    assert_eq!(step(click(10, 20, 3, 1)), r#"cua click '{"button":"right","x":10,"y":20}'"#);
    let one = r#"cua click '{"button":"left","x":1,"y":2}'"#;
    assert_eq!(step(click(1, 2, 1, 2)), format!("{one} && {one}"));
    assert_eq!(
        step(click(1, 2, 1, 9)),
        format!("{one} && {one} && {one}"),
        "at most a triple click"
    );
    assert_eq!(step(click(1, 2, 1, 0)), one, "at least one");
    assert_eq!(
        step(json!({"op": "drag", "fromX": 1, "fromY": 2, "toX": 3, "toY": 4})),
        r#"cua_win '1 2' drag '{"from_x":1,"from_y":2,"to_x":3,"to_y":4}'"#
    );
    assert_eq!(
        step(scroll(5, 6, "down", 0)),
        r#"cua_win '5 6' scroll '{"amount":1,"by":"line","direction":"down","x":5,"y":6}'"#
    );
    assert_eq!(step(typed("it's")), r#"cua_win '' type_text '{"text":"it'\''s"}'"#);
    assert_eq!(step(chord("Return")), r#"cua_win '' press_key '{"key":"return"}'"#);
    assert_eq!(
        step(chord("ctrl + Shift+L")),
        r#"cua_win '' hotkey '{"keys":["ctrl","shift","l"]}'"#
    );
}

fn base(key: &str) -> Value {
    op("computerRouteBase", json!({"key": key}))
}

const AGENT: &str = "agent_01JABCDEFGHJKMNPQRSTVWXYZ0";

#[test]
fn computer_keys_and_their_paths() {
    assert_eq!(op("computerLocalKey", json!({"id": "conv_mario"})), json!("local:conv_mario"));
    assert_eq!(op("computerLocalKey", json!({"id": "a b"})), Value::Null);
    assert_eq!(op("computerLocalKey", json!({"id": "a".repeat(65)})), Value::Null);
    assert_eq!(op("computerLocalKey", json!({"id": ""})), Value::Null);
    assert_eq!(base("local:conv_mario"), json!("v1/local-chiefs/conv_mario"));
    assert_eq!(base(AGENT), json!(format!("v1/chiefs/{AGENT}")));
    assert_eq!(base("local:../x"), Value::Null);
    assert_eq!(base("vm-1"), Value::Null);
    assert_eq!(base("agent_a-b"), Value::Null);
    assert_eq!(base(&format!("agent_{}", "a".repeat(59))), Value::Null);
    let agent = |path: &str| op("computerStatusAgent", json!({"path": path}));
    assert_eq!(agent(&format!("v1/chiefs/{AGENT}/computer")), json!(AGENT));
    assert_eq!(agent("/v1/local-chiefs/conv_mario/computer"), json!("local:conv_mario"));
    assert_eq!(agent(&format!("v1/chiefs/{AGENT}/computer/screen")), Value::Null);
    assert_eq!(agent("v1/chiefs/vm-1/computer"), Value::Null);
    assert_eq!(agent("v1/other/conv_mario/computer"), Value::Null);
}

#[test]
fn the_status_route_answer_parses() {
    let status = |body: Value| op("computerStatusBody", body);
    let paused = status(
        json!({"ok": true, "value": {"used": true, "computer": {"id": "vm-9", "state": "paused", "name": null}, "screen": {"width": 1280}}}),
    );
    assert_eq!(
        paused,
        json!({"used": true, "computer": {"id": "vm-9", "state": "paused"}, "acting": false, "entitled": null, "provisioning": false, "provisionError": null})
    );
    assert_eq!(
        status(json!({"ok": true, "value": {"used": false, "computer": null}}))["computer"],
        Value::Null
    );
    assert_eq!(status(json!({"ok": false, "error": {"code": "not_found"}})), Value::Null);
    assert_eq!(
        status(json!({"ok": true, "value": {"computer": null}})),
        Value::Null,
        "used is required"
    );
    assert_eq!(
        status(json!({"ok": true, "value": {"used": true, "computer": {"id": "vm-1"}}}))["computer"]
            ["state"],
        json!("unknown")
    );
    let making = status(
        json!({"ok": true, "value": {"used": false, "entitled": true, "provisioning": true, "acting": true, "computer": null}}),
    );
    assert_eq!(
        (making["entitled"].clone(), making["provisioning"].clone(), making["acting"].clone()),
        (json!(true), json!(true), json!(true))
    );
    let failed = status(
        json!({"ok": true, "value": {"used": false, "provision_error": "the desktop did not install", "computer": null}}),
    );
    assert_eq!(failed["provisionError"], json!("the desktop did not install"));
}

#[test]
fn the_lease_in_a_reply() {
    let control = |value: Value| op("computerControlState", json!({"control": value}));
    assert_eq!(
        control(json!({"holder": "human", "since_ms": 12, "reason": "Sign in"})),
        json!({"holder": "human", "sinceMs": 12, "reason": "Sign in"})
    );
    assert_eq!(
        control(json!({"holder": "chief", "reason": ""})),
        json!({"holder": "chief", "sinceMs": 0})
    );
    assert_eq!(
        control(json!({"holder": "chief", "since_ms": 1.9e3})),
        json!({"holder": "chief", "sinceMs": 1900})
    );
    assert_eq!(control(json!({"holder": "robot"})), Value::Null);
    assert_eq!(control(json!("chief")), Value::Null);
    assert_eq!(op("computerControlState", json!({})), Value::Null);
    let snapshot = |body: Value| op("computerSnapshotBody", body);
    assert_eq!(
        snapshot(
            json!({"ok": true, "value": {"control": {"holder": "human", "since_ms": 5}, "entitled": true}})
        ),
        json!({"control": {"holder": "human", "sinceMs": 5}, "entitled": true})
    );
    assert_eq!(
        snapshot(json!({"ok": true, "value": {}})),
        json!({"control": null, "entitled": null})
    );
    assert_eq!(snapshot(json!({"ok": false})), Value::Null);
}

#[test]
fn freestyle_states_and_plans() {
    let state = |freestyle: &str| op("computerVmState", json!({"freestyle": freestyle}));
    assert_eq!(state("running"), json!("live"));
    for asleep in ["paused", "suspended", "suspending", "stopped", "stopping"] {
        assert_eq!(state(asleep), json!("asleep"), "{asleep}");
    }
    for waking in ["starting", "resuming", "creating", "booting"] {
        assert_eq!(state(waking), json!("waking"), "{waking}");
    }
    assert_eq!(state("failed"), json!("unavailable"));
    let allows = |plan: Value| op("computerPlanAllows", json!({"planId": plan}));
    for plan in [
        "go",
        "pro",
        "max",
        "founders",
        "team",
        "Pro",
        "next_plus",
        "next_pro",
        "next_max",
        "stub_default",
    ] {
        assert_eq!(allows(json!(plan)), json!(true), "{plan}");
    }
    for plan in ["free", "none", "next_intro", "next_taste", "enterprise"] {
        assert_eq!(allows(json!(plan)), json!(false), "{plan}");
    }
    assert_eq!(allows(Value::Null), json!(true));
    assert_eq!(allows(json!("")), json!(true));
}

#[test]
fn a_chiefs_own_verb_goes_to_its_act_route() {
    let plan = |chief: &str, verb: &str, args: Option<&str>| {
        op("computerActPlan", json!({"chief": chief, "op": verb, "args": args}))
    };
    assert_eq!(
        plan("chief:conv_mario", "click", Some(r#"{"x":3,"y":4,"shot":false,"op":"setup"}"#)),
        json!({"key": "local:conv_mario", "body": {"op": "click", "x": 3, "y": 4, "shot": false}})
    );
    assert_eq!(
        plan("conv_mario", "type", Some(r#"{"text":"x"}"#))["key"],
        json!("local:conv_mario")
    );
    assert_eq!(plan("chief:conv_mario", "screenshot", None)["body"], json!({"op": "screenshot"}));
    assert_eq!(
        plan("chief:conv_mario", "screenshot", Some("[1]"))["body"],
        json!({"op": "screenshot"}),
        "not an object: no args"
    );
    assert_eq!(plan("chief:conv_mario", "setup", None), Value::Null, "not an act op");
    assert_eq!(plan("machine:vm-1", "click", None), Value::Null, "not a Chief of this Mac");
    assert_eq!(plan("", "click", None), Value::Null);
}
