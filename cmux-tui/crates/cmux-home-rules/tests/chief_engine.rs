//! chief_engine.*: the cases the Chief engine files decided in Swift (registry checks, the owner's
//! environment, the computer line's answer, the turn controls' state, a move's steps).

use cmux_home_rules::call;
use serde_json::{Value, json};

fn op(name: &str, request: Value) -> Value {
    call(&format!("chief_engine.{name}"), &request).unwrap_or_else(|e| panic!("{name}: {e:?}"))
}

#[test]
fn ops_are_listed() {
    let names = call("ops.list", &json!({})).unwrap();
    assert!(names.as_array().unwrap().contains(&json!("chief_engine.turnUpdate")));
}

#[test]
fn registry_ids() {
    for (text, want) in [
        (" agent_muse ", json!("agent_muse")),
        ("agent/../x", Value::Null),
        ("", Value::Null),
        ("   ", Value::Null),
        ("chief-1", json!("chief-1")),
        ("é", Value::Null),
        ("a b", Value::Null),
    ] {
        assert_eq!(op("registryId", json!({"text": text})), want, "{text:?}");
    }
    assert_eq!(op("registryId", json!({})), Value::Null);
    let long = "a".repeat(128);
    assert_eq!(op("registryId", json!({"text": long})), json!(long));
    assert_eq!(op("registryId", json!({"text": "a".repeat(129)})), Value::Null);
}

#[test]
fn registry_values() {
    assert_eq!(op("registryModel", json!({"text": "  gpt-5 \n"})), json!("gpt-5"));
    assert_eq!(op("registryModel", json!({"text": " \t"})), Value::Null);
    assert_eq!(op("registryModel", json!({})), Value::Null);
    assert_eq!(op("registryEffort", json!({"text": "high"})), json!("high"));
    assert_eq!(op("registryEffort", json!({"text": ""})), Value::Null);
    assert_eq!(op("registryEffort", json!({"text": " "})), json!(" "));
}

#[test]
fn owner_environment_adds_the_tools_socket_and_the_brains() {
    let env = op(
        "ownerEnvironment",
        json!({"process": {"PATH": "/bin"}, "muxHome": "/h/mux/", "brains": "{\"a\":1}"}),
    );
    assert_eq!(
        env,
        json!({"PATH": "/bin", "CMUX_TUI_CHIEF_TOOLS_SOCKET": "/h/mux/optchat/tools.sock",
               "CMUX_TUI_CHIEF_BRAINS": "{\"a\":1}"})
    );
    // No brains: the app's own value does not stay.
    let env = op(
        "ownerEnvironment",
        json!({"process": {"CMUX_TUI_CHIEF_BRAINS": "old"}, "muxHome": "/h/mux"}),
    );
    assert_eq!(env, json!({"CMUX_TUI_CHIEF_TOOLS_SOCKET": "/h/mux/optchat/tools.sock"}));
}

#[test]
fn computer_route_is_the_lone_computer_field() {
    assert_eq!(
        op("computerRoute", json!({"fields": {"computer": "machine:1"}})),
        json!({"computer": true, "value": "machine:1"})
    );
    assert_eq!(
        op("computerRoute", json!({"fields": {"computer": null}})),
        json!({"computer": true, "value": "default"})
    );
    assert_eq!(
        op("computerRoute", json!({"fields": {"computer": "x", "model": "m"}}))["computer"],
        json!(false)
    );
    assert_eq!(op("computerRoute", json!({"fields": {"model": "m"}}))["computer"], json!(false));
    assert_eq!(op("computerRoute", json!({"fields": {}}))["computer"], json!(false));
}

#[test]
fn computer_reply_took_refused_or_silent() {
    let reply = |text: Value| op("computerReply", json!({"reply": text}));
    assert_eq!(reply(json!("{\"ok\":true}\n"))["outcome"], json!("took"));
    assert_eq!(
        reply(json!("{\"error\":{\"message\":\"no such machine\"}}\n")),
        json!({"outcome": "refused", "message": "no such machine"})
    );
    assert_eq!(
        reply(json!("{\"error\":{}}")),
        json!({"outcome": "refused", "message": "The Chief did not take this computer."})
    );
    assert_eq!(
        reply(json!("{\"error\":\"flat\"}"))["outcome"],
        json!("took"),
        "an error that is not an object is not a refusal"
    );
    for silent in [json!(""), json!("not json"), json!("[1]"), Value::Null] {
        assert_eq!(reply(silent.clone())["outcome"], json!("silent"), "{silent}");
    }
    assert_eq!(op("computerReply", json!({}))["outcome"], json!("silent"));
}

fn update(extra: Value) -> Value {
    let mut request = json!({
        "sequence": 5, "working": false, "stopped": true, "generation": 3, "hadControl": true,
        "named": "muse", "isChief": true, "isHosted": false, "nextSequence": 5,
        "nextWorking": false, "nextNamed": "muse", "inFlight": false,
    });
    for (key, value) in extra.as_object().unwrap() {
        request[key] = value.clone();
    }
    op("turnUpdate", request)
}

#[test]
fn an_unchanged_snapshot_keeps_the_stop() {
    let reply = update(json!({}));
    assert_eq!(reply["generation"], json!(3));
    assert_eq!(reply["stopped"], json!(true));
    assert_eq!(reply["hasControl"], json!(true));
    assert_eq!(reply["continueAvailable"], json!(true));
}

#[test]
fn a_change_ends_the_stopped_generation() {
    for change in [
        json!({"nextSequence": 6}),
        json!({"nextNamed": "other"}),
        json!({"nextNamed": null}),
        json!({"nextWorking": true}),
        json!({"hadControl": false}),
        json!({"isChief": false}),
        json!({"isHosted": true}),
    ] {
        let reply = update(change.clone());
        assert_eq!(reply["generation"], json!(4), "{change}");
        assert_eq!(reply["stopped"], json!(false), "{change}");
        assert_eq!(reply["continueAvailable"], json!(false), "{change}");
    }
}

#[test]
fn work_that_goes_on_or_ends_keeps_the_generation() {
    // Already working and still working is no new work; working that ends is no change either.
    assert_eq!(update(json!({"working": true, "nextWorking": true}))["generation"], json!(3));
    let ended = update(json!({"working": true, "nextWorking": false}));
    assert_eq!(ended["generation"], json!(3));
    assert_eq!(ended["continueAvailable"], json!(true));
}

#[test]
fn no_control_means_no_chief_control_and_no_continue() {
    let reply = update(json!({"isHosted": true}));
    assert_eq!(reply["hasControl"], json!(false));
    assert_eq!(reply["named"], Value::Null);
    // Without a control held, a Chief's update always starts a new generation.
    let reply = update(json!({"hadControl": false, "isChief": false}));
    assert_eq!(reply["generation"], json!(4));
    assert_eq!(reply["hasControl"], json!(false));
}

#[test]
fn continue_waits_for_a_request_to_end() {
    assert_eq!(update(json!({"inFlight": true}))["continueAvailable"], json!(false));
}

fn outcome(name: &str, extra: Value) -> Value {
    let mut request = json!({"began": 2, "generation": 2, "stopped": false, "hasControl": true});
    for (key, value) in extra.as_object().unwrap() {
        request[key] = value.clone();
    }
    op(name, request)
}

#[test]
fn a_stop_answer() {
    let took = outcome("turnStopOutcome", json!({"flag": true}));
    assert_eq!(took["stopped"], json!(true));
    assert_eq!(took["continueAvailable"], json!(true));
    // The brain had no turn to stop.
    assert_eq!(outcome("turnStopOutcome", json!({"flag": false}))["stopped"], json!(false));
    // A stop kept stays after a later answer of false.
    assert_eq!(
        outcome("turnStopOutcome", json!({"flag": false, "stopped": true}))["stopped"],
        json!(true)
    );
    let failed = outcome("turnStopOutcome", json!({"failed": true}));
    assert_eq!(failed["reportFailure"], json!(true));
    assert_eq!(failed["stopped"], json!(false));
    // An answer of an earlier generation changes and reports nothing.
    let stale = outcome("turnStopOutcome", json!({"flag": true, "generation": 3}));
    assert_eq!(stale["stopped"], json!(false));
    let stale = outcome("turnStopOutcome", json!({"failed": true, "generation": 3}));
    assert_eq!(stale["reportFailure"], json!(false));
}

#[test]
fn a_continue_answer() {
    let continued = outcome("turnContinueOutcome", json!({"stopped": true, "flag": true}));
    assert_eq!(continued["stopped"], json!(false));
    let busy =
        outcome("turnContinueOutcome", json!({"stopped": true, "flag": false, "reason": "busy"}));
    assert_eq!(busy["stopped"], json!(true));
    assert_eq!(busy["continueAvailable"], json!(true));
    let other =
        outcome("turnContinueOutcome", json!({"stopped": true, "reason": "nothing_to_continue"}));
    assert_eq!(other["stopped"], json!(false));
    assert_eq!(
        outcome("turnContinueOutcome", json!({"stopped": true, "failed": true}))["stopped"],
        json!(true)
    );
    let stale =
        outcome("turnContinueOutcome", json!({"stopped": true, "flag": true, "generation": 9}));
    assert_eq!(stale["stopped"], json!(true));
}

#[test]
fn start_now_and_restart() {
    assert_eq!(op("turnStartNow", json!({"started": true, "name": "a"})), Value::Null);
    assert_eq!(
        op("turnStartNow", json!({"started": false, "note": "at cap", "name": "a"})),
        json!("at cap")
    );
    assert_eq!(op("turnStartNow", json!({"started": false, "name": "a"})), json!("a"));
    assert_eq!(op("turnRestart", json!({"errors": []})), Value::Null);
    assert_eq!(op("turnRestart", json!({"errors": ["a: x", "b: y"]})), json!("a: x; b: y"));
}

#[test]
fn a_commands_text() {
    let text =
        |out: &str, err: &str| op("teleportOutputText", json!({"stdout": out, "stderr": err}));
    assert_eq!(text("moved\n", ""), json!("moved"));
    assert_eq!(text("", " warning \n"), json!("warning"));
    assert_eq!(text("a\n", "b\n"), json!("a\n\nb"));
    assert_eq!(text("", ""), json!(""));
}

#[test]
fn the_dry_runs_next_step() {
    let next = |ok, interactive, confirmed| {
        op("teleportDryRun", json!({"ok": ok, "interactive": interactive, "confirmed": confirmed}))
    };
    assert_eq!(next(false, true, true), json!("failed"));
    assert_eq!(next(true, true, false), json!("declined"));
    assert_eq!(next(true, true, true), json!("move"));
    // A script's run asks no one.
    assert_eq!(next(true, false, false), json!("move"));
}

#[test]
fn the_summary() {
    assert_eq!(op("teleportSummary", json!({"moved": "done"})), json!("done"));
    assert_eq!(
        op("teleportSummary", json!({"moved": "done", "reach": "reachable"})),
        json!("done\n\nreachable")
    );
    assert_eq!(op("teleportSummary", json!({"moved": "done", "reach": ""})), json!("done\n\n"));
}

#[test]
fn a_read_of_the_marker() {
    let read = |first, unchanged, moved, has_event, away| {
        op(
            "teleportRefresh",
            json!({"first": first, "unchanged": unchanged, "moved": moved, "hasEvent": has_event, "away": away}),
        )
    };
    // The first read is the start, never an event, but a home already moved starts the watch.
    assert_eq!(
        read(true, true, true, true, true),
        json!({"apply": true, "announce": false, "watch": true})
    );
    assert_eq!(
        read(true, false, false, false, false),
        json!({"apply": true, "announce": false, "watch": false})
    );
    // Later: nothing changed, nothing happens.
    assert_eq!(
        read(false, true, true, true, true),
        json!({"apply": false, "announce": false, "watch": false})
    );
    assert_eq!(
        read(false, false, true, true, true),
        json!({"apply": true, "announce": true, "watch": true})
    );
    // The Chief came back to this Mac: announced, no watch.
    assert_eq!(
        read(false, false, true, true, false),
        json!({"apply": true, "announce": true, "watch": false})
    );
    // Marks changed without a new place (a hold ended): shown, not watched.
    assert_eq!(
        read(false, false, false, false, true),
        json!({"apply": true, "announce": false, "watch": false})
    );
}
