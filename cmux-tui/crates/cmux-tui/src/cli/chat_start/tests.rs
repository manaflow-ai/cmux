use std::cell::Cell;

use serde_json::{Value, json};

use super::super::agents::turn::Outcome;
use super::super::cloud_start_chat::Machine;
use super::joined::{self, Carrier, JoinedMachine, Settled, Sources};
use std::time::Duration;

use super::{
    Parsed, Reads, Route, Start, TAKES_VALUE, USAGE, cloud_words, global_words, here_preflight,
    here_wait, here_words, in_environment, list_spellings, names_cloud, new_args, parse,
    parse_with, peer_words, pick_target, read_setting, route, route_or_joined, route_start,
    setting_stream, start_words, verb_not_prompt,
};

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|word| (*word).to_owned()).collect()
}

fn start(list: &[&str]) -> Start {
    match parse(&words(list), None).unwrap() {
        Parsed::Run(start) => start,
        Parsed::Help => panic!("help"),
    }
}

/// The daemon answers `machine.list` with a bare array (resource_api.rs `MachineList`).
fn catalog() -> Value {
    json!([
        {"id": "machine_mac", "name": "local", "origin": "local",
         "capabilities": ["terminal", "workspace", "agent_session"]},
        {"id": "machine_vm", "name": "dev", "origin": "cloud", "status": "running",
         "capabilities": ["terminal", "agent_session"]},
        {"id": "machine_box", "name": "box", "origin": "ssh", "status": "running",
         "capabilities": ["terminal", "agent_session"]},
        {"id": "machine_term", "name": "term", "origin": "ssh", "status": "running",
         "capabilities": ["terminal"]},
        {"id": "machine_nap", "name": "nap", "origin": "server", "status": "unavailable",
         "capabilities": ["agent_session"]},
        {"id": "machine_twin_a", "name": "twin", "origin": "ssh", "status": "running",
         "capabilities": ["agent_session"]},
        {"id": "machine_twin_b", "name": "twin", "origin": "ssh", "status": "running",
         "capabilities": ["agent_session"]},
        {"id": "machine_cloud_named", "name": "cloud", "origin": "cloud", "status": "running",
         "capabilities": ["agent_session"]},
    ])
}

/// The app's `cloud list-machines` answer.
fn listed() -> Value {
    json!({"account": {"signed_in": true}, "machines": [
        {"machine_id": "vm-dev", "title": "dev"},
        {"machine_id": "vm-a", "title": "twin-title"},
        {"machine_id": "vm-b", "title": "twin-title"},
        {"machine_id": "vm-cloud-named", "title": "cloud"},
    ]})
}

/// The `_acpmux/peers` answer of the acpmux a chat here starts in: the machines New Agent Chat's
/// Environment picker lists (an ssh peer the person added, one reconnecting, one only the hub
/// reaches, and `box`, which the catalog also has as an ssh device with no route of its own).
fn peers() -> Value {
    json!({"peers": [
        {"name": "studio", "url": "ssh://studio", "connected": true, "state": "connected"},
        {"name": "box", "url": "ssh://box", "connected": true, "state": "connected"},
        {"name": "napping", "url": "ssh://napping", "connected": false, "state": "reconnecting"},
        {"name": "old", "url": "ws://old", "connected": true},
        {"name": "far", "connected": true, "state": "connected", "via": "hub"},
    ]})
}

/// A peers read a route must not make.
fn unread_peers() -> Result<Value, String> {
    panic!("peers read")
}

/// An acpmux with no peers: a name the catalog does not route falls through to a joined machine.
fn no_peers() -> Result<Value, String> {
    Ok(json!({"peers": []}))
}

/// `route` with the fixtures, signed in or not.
fn at(on: &str, signed_in: bool) -> Result<Route, Value> {
    route(
        Some(on),
        Reads {
            catalog: || Ok(catalog()),
            signed_in: || Ok(signed_in),
            cloud_machines: || Ok(listed()),
            peers: || Ok(peers()),
        },
    )
}

fn code(result: Result<Route, Value>) -> String {
    let error = result.unwrap_err();
    assert!(error["details"]["next"].as_str().is_some_and(|next| !next.is_empty()), "{error}");
    error["code"].as_str().unwrap().to_owned()
}

#[test]
fn no_target_is_a_chat_here() {
    let parsed = start(&[]);
    assert_eq!(parsed.on, None);
    assert_eq!(start(&["--", "hi there"]).prompt.as_deref(), Some("hi there"));
    assert_eq!(start(&["--agent", "codex", "hi"]).prompt.as_deref(), Some("hi"));
    assert_eq!(
        here_words(&words(&["--socket", "/s"]), &start(&["--agent", "codex", "--cwd", "/w", "hi"]))
            .unwrap(),
        words(&[
            "--socket",
            "/s",
            "agents",
            "chat",
            "new",
            "--harness",
            "codex",
            "--cwd",
            "/w",
            "--",
            "hi"
        ])
    );
    let unread = || -> Result<Value, Value> { panic!("read") };
    let reads = Reads {
        catalog: unread,
        signed_in: || panic!("asked"),
        cloud_machines: unread,
        peers: unread_peers,
    };
    assert_eq!(route(None, reads), Ok(Route::Here));
    assert_eq!(at("here", false), Ok(Route::Here));
}

#[test]
fn one_flag_names_every_target() {
    assert_eq!(start(&["--on", "machine_box"]).on.as_deref(), Some("machine_box"));
    assert_eq!(start(&["--on=cloud"]).on.as_deref(), Some("cloud"));
    assert_eq!(start(&["--on", "vm:new", "go"]).on.as_deref(), Some("vm:new"));
    assert!(parse(&words(&["--on", " "]), None).is_err());
    assert!(parse(&words(&["--on", "a", "--on", "b"]), None).is_err());
    assert!(parse(&words(&["--on", "vm:"]), None).is_err());
    assert!(parse(&words(&["--prompt", "a", "b"]), None).is_err());
    // The old per-kind flags are not flags.
    assert!(parse(&words(&["--device", "machine_box"]), None).is_err());
    assert!(parse(&words(&["--vm", "new"]), None).is_err());
    assert_eq!(parse(&words(&["--help"]), None).unwrap(), Parsed::Help);
}

#[test]
fn cmux_target_names_the_target_when_on_is_absent() {
    let with_env = |list: &[&str], env: &str| match parse(&words(list), Some(env.into())).unwrap() {
        Parsed::Run(start) => start.on,
        Parsed::Help => panic!(),
    };
    assert_eq!(with_env(&["hi"], "vm:dev").as_deref(), Some("vm:dev"));
    assert_eq!(with_env(&["--on", "here", "hi"], "vm:dev").as_deref(), Some("here"));
    assert_eq!(with_env(&["hi"], "  "), None);
}

/// `--on` > `CMUX_ON` > the `chat.on` setting > here; the setting is read only when both are absent.
#[test]
fn the_target_is_on_then_cmux_on_then_the_setting_then_here() {
    let some = |text: &str| Some(text.to_owned());
    let read = Cell::new(0);
    let setting = |value: Option<&'static str>| {
        let read = &read;
        move || {
            read.set(read.get() + 1);
            value.map(str::to_owned)
        }
    };
    assert_eq!(pick_target(some("box"), some("vm:dev"), setting(Some("cloud"))), some("box"));
    assert_eq!(pick_target(None, some("vm:dev"), setting(Some("cloud"))), some("vm:dev"));
    assert_eq!(read.get(), 0, "the setting is not read when --on or CMUX_ON names a target");
    assert_eq!(pick_target(None, None, setting(Some(" cloud "))), some("cloud"));
    assert_eq!(pick_target(None, some("  "), setting(Some("vm:new"))), some("vm:new"));
    assert_eq!(pick_target(None, None, setting(Some(""))), None);
    assert_eq!(pick_target(None, None, setting(None)), None);
    assert_eq!(read.get(), 4);
}

#[test]
fn cmux_chat_reads_the_setting_only_without_on_and_cmux_on() {
    let read = Cell::new(false);
    let on = |list: &[&str], env: Option<&str>| {
        read.set(false);
        let setting = || {
            read.set(true);
            Some("cloud".to_owned())
        };
        match parse_with(&words(list), env.map(str::to_owned), setting).unwrap() {
            Parsed::Run(start) => (start.on, read.get()),
            Parsed::Help => (None, read.get()),
        }
    };
    assert_eq!(on(&["hi"], None), (Some("cloud".into()), true));
    assert_eq!(on(&["--on", "here", "hi"], None), (Some("here".into()), false));
    assert_eq!(on(&["hi"], Some("vm:dev")), (Some("vm:dev".into()), false));
    assert_eq!(on(&["--help"], None), (None, false));
    assert!(parse_with(&words(&["hi"]), None, || Some("vm:".into())).is_err());
}

#[test]
fn a_vm_chat_is_the_cloud_start_chat_run() {
    let vm =
        start(&["--on", "vm:dev", "--agent", "codex", "--wait", "--timeout", "60", "-p", "go"]);
    assert_eq!(
        cloud_words(&vm, &Machine::Target("vm-dev".into())).unwrap(),
        words(&[
            "--prompt",
            "go",
            "--target",
            "machine:vm-dev",
            "--agent",
            "codex",
            "--timeout",
            "60",
            "--wait"
        ])
    );
    assert_eq!(cloud_words(&start(&["go"]), &Machine::New).unwrap(), words(&["--prompt", "go"]));
    // A Cloud chat needs a prompt, and takes no chat name.
    assert!(cloud_words(&start(&[]), &Machine::New).is_err());
    // The chat's name, apart from the machine's (`--on vm:NAME`).
    assert_eq!(
        cloud_words(&start(&["--name", "n", "go"]), &Machine::Named("box".into())).unwrap(),
        words(&["--prompt", "go", "--name", "box", "--chat-name", "n"])
    );
    assert_eq!(
        cloud_words(&start(&["--name", "n", "--force", "go"]), &Machine::New).unwrap(),
        words(&["--prompt", "go", "--chat-name", "n", "--force"])
    );
    assert!(cloud_words(&start(&["--force", "go"]), &Machine::New).is_err());
    // Leo, 2026-11-29: "now we need to have stuff better for autocloud": a Cloud chat in a clone.
    assert_eq!(
        cloud_words(&start(&["--repo", "manaflow-ai/cmux@main", "go"]), &Machine::New).unwrap(),
        words(&["--prompt", "go", "--repo", "manaflow-ai/cmux", "--ref", "main"])
    );
    assert!(
        cloud_words(&start(&["--repo", "https://gitlab.com/g/p", "go"]), &Machine::New).is_err()
    );
}

/// Leo, 2026-11-10: a Cloud chat runs the Claude model the person asked for. `--model` reaches
/// `cloud start-chat`, which hands it to `cloud start-session --model`.
#[test]
fn a_cloud_chat_takes_the_model_asked_for() {
    let vm = start(&["--on", "vm:dev", "--model", "claude-haiku-5-5", "-p", "go"]);
    let words_out = cloud_words(&vm, &Machine::Target("vm-dev".into())).unwrap();
    assert_eq!(
        words_out,
        words(&["--prompt", "go", "--target", "machine:vm-dev", "--model", "claude-haiku-5-5"])
    );
    let super::super::cloud_start_chat::Parsed::Run(request) =
        super::super::cloud_start_chat::parse(&words_out, || Ok(String::new())).unwrap()
    else {
        panic!("help")
    };
    assert_eq!(request.model.as_deref(), Some("claude-haiku-5-5"));
    assert_eq!(request.agent, "claude");
}

/// Leo, 2026-11-10: "Does it work across every expected possible workspace?" `cmux chat --on
/// vm:new` copied no folder, so a chat started from a project never saw it. `--from-folder DIR`
/// goes to `cloud start-chat --from-folder`, which copies it the way New Cloud chat does.
#[test]
fn from_folder_goes_to_the_cloud_start() {
    let picked = start(&["--on", "vm:new", "--from-folder", ".", "go"]);
    assert_eq!(picked.from_folder.as_deref(), Some("."));
    assert_eq!(
        cloud_words(&picked, &Machine::New).unwrap(),
        words(&["--prompt", "go", "--from-folder", "."])
    );
    assert!(TAKES_VALUE.contains(&"--from-folder"));
    assert!(USAGE.get().contains("--from-folder DIR"));
    assert!(parse(&words(&["--from-folder", "a", "--from-folder", "b", "go"]), None).is_err());
}

/// The copy-size refusal's recovery, `--allow-large`, works on `cmux chat` too: it goes to the
/// Cloud start with the folder.
#[test]
fn allow_large_goes_to_the_cloud_start() {
    let picked = start(&["--on", "vm:new", "--from-folder", ".", "--allow-large", "go"]);
    assert!(picked.allow_large);
    assert_eq!(
        cloud_words(&picked, &Machine::New).unwrap(),
        words(&["--prompt", "go", "--from-folder", ".", "--allow-large"])
    );
}

/// Leo, 2026-11-06: "Shared chat commands can start in cloud." `cmux chat --on cloud` takes the
/// Environment the composer's chip picks: none is Auto, and one makes the chat's machine in it.
#[test]
fn a_cloud_chat_takes_an_environment_and_auto_is_none() {
    let auto = start(&["--on", "cloud", "go"]);
    assert_eq!(auto.environment, None);
    assert_eq!(
        in_environment(&auto, Route::Cloud(Machine::Target("vm-dev".into()))),
        Ok(Route::Cloud(Machine::Target("vm-dev".into())))
    );
    assert_eq!(in_environment(&start(&["go"]), Route::Here), Ok(Route::Here));

    let picked = start(&["--on", "cloud", "--environment", "staging-db", "go"]);
    assert_eq!(picked.environment.as_deref(), Some("staging-db"));
    assert!(TAKES_VALUE.contains(&"--environment"));
    // cmux Cloud's choice of place: a new machine in the environment, decided before any VM is
    // read, so the VM `--on cloud` alone would pick from yours never matters.
    let reads = |signed_in: bool| Reads {
        catalog: || -> Result<Value, Value> { panic!("no catalog read") },
        signed_in: move || Ok(signed_in),
        cloud_machines: || -> Result<Value, Value> { panic!("no VM is looked at") },
        peers: unread_peers,
    };
    assert_eq!(route_start(&picked, reads(true)), Ok(Route::Cloud(Machine::New)));
    let signed_out = route_start(&picked, reads(false)).unwrap_err();
    assert_eq!(signed_out["code"], "chat_target.signed_out");
    assert_eq!(
        cloud_words(&picked, &Machine::New).unwrap(),
        words(&["--prompt", "go", "--environment", "staging-db"])
    );
    let made = start(&["--on", "vm:new", "--environment=env_1", "go"]);
    assert_eq!(in_environment(&made, Route::Cloud(Machine::New)), Ok(Route::Cloud(Machine::New)));
    // Refused, never dropped: a VM that exists has its environment, and a chat here has none.
    let existing = start(&["--on", "vm:dev", "--environment", "env_1", "go"]);
    assert!(in_environment(&existing, Route::Cloud(Machine::Target("vm-dev".into()))).is_err());
    let here = start(&["--environment", "env_1", "go"]);
    assert!(in_environment(&here, Route::Here).is_err());
    assert!(parse(&words(&["--environment", " ", "go"]), None).is_err());
    assert!(USAGE.get().contains("--environment ENV"));
}

/// Before, `cmux chat --prompt X --wait` here was refused ("--wait and --timeout wait for a Cloud
/// chat; for a chat here, `cmux agents wait`"): a chat here took three commands. Now it waits, as
/// a Cloud chat does, with Cloud's default and cap.
#[test]
fn a_chat_here_waits_for_its_reply_as_a_cloud_chat_does() {
    assert_eq!(here_wait(&start(&["go"])).unwrap(), None);
    assert_eq!(here_wait(&start(&["--wait", "go"])).unwrap(), Some(Duration::from_secs(900)));
    assert_eq!(
        here_wait(&start(&["--wait", "--timeout", "60", "go"])).unwrap(),
        Some(Duration::from_secs(60))
    );
    assert_eq!(
        here_wait(&start(&["--wait", "--timeout", "999999", "go"])).unwrap(),
        Some(Duration::from_secs(4 * 60 * 60))
    );
    // `--timeout` alone bounds nothing, and is seconds, more than none.
    assert!(here_wait(&start(&["--timeout", "60", "go"])).is_err());
    assert!(here_wait(&start(&["--wait", "--timeout", "0", "go"])).is_err());
    assert!(here_wait(&start(&["--wait", "--timeout", "soon", "go"])).is_err());
    // The start it waits on is the `agents chat new` a chat here always was.
    let waits = start(&["--wait", "--agent", "codex", "--name", "n", "--prompt", "go"]);
    assert_eq!(
        new_args(&waits).unwrap(),
        words(&["--harness", "codex", "--name", "n", "--", "go"])
    );
    let mut expected = words(&["agents", "chat", "new"]);
    expected.extend(new_args(&waits).unwrap());
    assert_eq!(here_words(&[], &waits).unwrap(), expected);
    assert!(!USAGE.get().contains("Wait for a Cloud chat"), "the help says --wait works here too");
}

#[test]
fn vm_targets_are_new_or_an_existing_vm_never_made_for_them() {
    assert_eq!(at("vm:new", true), Ok(Route::Cloud(Machine::New)));
    assert_eq!(at("vm:vm-dev", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(at("vm:machine:vm-dev", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(at("vm:dev", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(code(at("vm:nothing", true)), "chat_target.unknown_vm");
    assert_eq!(code(at("vm:twin-title", true)), "chat_target.unknown_vm");
}

#[test]
fn cloud_is_a_selector_and_needs_a_sign_in() {
    // Four VMs, none running: `vm` asks which one; `cloud` never asks, and has none to reuse.
    assert_eq!(code(at("vm", true)), "chat_target.which_vm");
    assert_eq!(at("cloud", true), Ok(Route::Cloud(Machine::New)));
    for on in ["cloud", "vm"] {
        assert_eq!(code(at(on, false)), "chat_target.signed_out");
    }
    // A device named "cloud" is reached by its id, never by the selector.
    assert_eq!(
        at("machine_cloud_named", true),
        Ok(Route::Cloud(Machine::Target("vm-cloud-named".into())))
    );
}

/// `--on vm` with the app's VM list `listed`.
fn on_vm(listed: Value) -> Result<Route, Value> {
    route(
        Some("vm"),
        Reads {
            catalog: || -> Result<Value, Value> { panic!("catalog") },
            signed_in: || Ok(true),
            cloud_machines: || Ok(listed),
            peers: unread_peers,
        },
    )
}

/// `--on cloud` with the app's VM list `listed`.
fn on_cloud(listed: Value) -> Result<Route, Value> {
    route(
        Some("cloud"),
        Reads {
            catalog: || -> Result<Value, Value> { panic!("catalog") },
            signed_in: || Ok(true),
            cloud_machines: || Ok(listed),
            peers: unread_peers,
        },
    )
}

/// Leo's NIGHTLY, 2026-11-11: `cmux chat --on cloud` with seven VMs refused `which_vm`, though its
/// help says "cmux Cloud runs it; where may change". cmux Cloud picks without asking, and since
/// 2026-11-29 ("never reuse any machines") it always picks a new VM, whatever the list holds.
#[test]
fn cloud_always_makes_a_new_vm_and_never_asks() {
    let vm = |id: &str, title: &str, status: &str| {
        json!({"machine_id": id, "title": title, "status": status, "created_by": "user_a",
               "created_at": "2026-11-10T23:56:32Z"})
    };
    let leo = |rows: Vec<Value>| json!({"account": {"signed_in": true}, "machines": rows});
    let seven = vec![
        vm("vm_e35", "chat-91c33c40", "paused"),
        vm("vm_4e2", "Cloud Machine 2", "running"),
        vm("vm_c4f", "chat-1ee79169fa414849", "running"),
    ];
    assert_eq!(on_cloud(leo(seven.clone())), Ok(Route::Cloud(Machine::New)));
    // `--on vm` still asks.
    assert_eq!(code(on_vm(leo(seven))), "chat_target.which_vm");
    assert_eq!(on_cloud(leo(vec![])), Ok(Route::Cloud(Machine::New)));
    // Signed out, or not loaded yet: refused as `--on vm` refuses, never a new VM.
    let out = json!({"account": {"signed_in": false}, "machines": []});
    assert_eq!(code(on_cloud(out)), "chat_target.signed_out");
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    assert_eq!(code(on_cloud(unloaded)), "chat_target.unavailable");
}

#[test]
fn vm_reuses_my_vm_and_makes_one_only_when_i_have_none() {
    let vm = |id: &str, status: &str| json!({"machine_id": id, "title": id, "status": status});
    let mine = |rows: Vec<Value>| json!({"account": {"signed_in": true}, "machines": rows});
    // No VMs, or only failed and going ones: a new VM.
    assert_eq!(on_vm(mine(vec![])), Ok(Route::Cloud(Machine::New)));
    let gone = vec![vm("vm-x", "failed"), vm("vm-y", "deleting")];
    assert_eq!(on_vm(mine(gone)), Ok(Route::Cloud(Machine::New)));
    // My one VM, paused too (the app resumes it for the chat).
    let paused = vec![vm("vm-dev", "paused"), vm("vm-x", "failed")];
    assert_eq!(on_vm(mine(paused)), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    // Of several, the one running.
    let several = vec![vm("vm-a", "paused"), vm("vm-b", "running"), vm("vm-c", "paused")];
    assert_eq!(on_vm(mine(several)), Ok(Route::Cloud(Machine::Target("vm-b".into()))));
    // Several and not one running: refused with their names, never a guess or a new VM.
    let unsure = on_vm(mine(vec![vm("vm-a", "paused"), vm("vm-b", "paused")]));
    let error = unsure.clone().unwrap_err();
    assert_eq!(code(unsure), "chat_target.which_vm");
    assert_eq!(error["details"]["names"], json!(["vm-a", "vm-b"]));
    assert!(error["message"].as_str().unwrap().contains("--on vm:new"), "{error}");
    // My only VM is still being made: say to retry, never start a second one.
    let making = json!({"account": {"signed_in": true}, "machines": [],
                        "creating": [{"creation_id": "c-1", "status": "creating"}]});
    let starting = on_vm(making).unwrap_err();
    assert_eq!(
        (starting["code"].as_str(), starting["retryable"].as_bool()),
        (Some("chat_target.vm_starting"), Some(true))
    );
    let failed = json!({"account": {"signed_in": true}, "machines": [],
                        "creating": [{"creation_id": "c-1", "status": "failed"}]});
    assert_eq!(on_vm(failed), Ok(Route::Cloud(Machine::New)));
    // Not loaded yet: say to retry, never make a VM I may already have.
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    assert_eq!(code(on_vm(unloaded)), "chat_target.unavailable");
    // `vm:NAME` too: not loaded is a retry, never an unknown VM.
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    let named = route(
        Some("vm:dev"),
        Reads {
            catalog: || -> Result<Value, Value> { panic!("catalog") },
            signed_in: || Ok(true),
            cloud_machines: || Ok(unloaded),
            peers: unread_peers,
        },
    )
    .unwrap_err();
    assert_eq!(
        (named["code"].as_str(), named["retryable"].as_bool()),
        (Some("chat_target.unavailable"), Some(true))
    );
    // A Cloud VM named as a device too.
    let unloaded = json!({"account": {"signed_in": true}, "loaded": false, "machines": []});
    let device = route(
        Some("machine_vm"),
        Reads {
            catalog: || Ok(catalog()),
            signed_in: || Ok(true),
            cloud_machines: || Ok(unloaded),
            peers: unread_peers,
        },
    )
    .unwrap_err();
    assert_eq!(
        (device["code"].as_str(), device["retryable"].as_bool()),
        (Some("chat_target.unavailable"), Some(true))
    );
    // Signed out by the list, though the sign-in read said yes.
    let out = json!({"account": {"signed_in": false}, "machines": []});
    assert_eq!(code(on_vm(out)), "chat_target.signed_out");
}

#[test]
fn devices_are_checked_against_the_daemons_catalog() {
    let asked = Cell::new(false);
    let reads = Reads {
        catalog: || Ok(catalog()),
        signed_in: || {
            asked.set(true);
            Ok(false)
        },
        cloud_machines: || -> Result<Value, Value> { panic!("listed") },
        peers: unread_peers,
    };
    // The local device needs no sign-in, and is not asked for one.
    assert_eq!(route(Some("machine_mac"), reads), Ok(Route::Here));
    assert!(!asked.get());
    assert_eq!(at("local", false), Ok(Route::Here));
    // A connected Cloud VM by id or name, signed in: the app's existing VM.
    assert_eq!(at("machine_vm", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(at("dev", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(code(at("machine_vm", false)), "chat_target.signed_out");
    // Refusals the SDK names, each with what to run next.
    assert_eq!(code(at("machine_gone", true)), "chat_target.unknown_device");
    assert_eq!(code(at("machine_term", true)), "chat_target.not_permitted");
    assert_eq!(code(at("machine_nap", true)), "chat_target.unavailable");
    // A name of two devices names none.
    assert_eq!(code(at("twin", true)), "chat_target.ambiguous_device");
    // An ssh device that passes the check has no CLI route yet: refused, never started elsewhere.
    assert_eq!(code(at("machine_box", true)), "chat_target.no_route");
    let unknown = at("machine_gone", true).unwrap_err();
    assert!(unknown["message"].as_str().unwrap().contains("cmux machine list"), "{unknown}");
}

/// The object form of the catalog reads the same.
#[test]
fn the_object_catalog_reads_like_the_daemons_array() {
    let object = || Ok(json!({"machines": catalog()}));
    for on in ["machine_mac", "dev", "twin", "machine_box", "machine_gone"] {
        let reads = Reads {
            catalog: object,
            signed_in: || Ok(true),
            cloud_machines: || Ok(listed()),
            peers: || Ok(peers()),
        };
        assert_eq!(route(Some(on), reads), at(on, true), "{on}");
    }
}

/// A connected Cloud device runs on the app's existing VM, by id or by its one title, and is
/// refused when the app lists none or several.
#[test]
fn a_cloud_device_is_an_existing_cloud_vm() {
    let with = |listed: Value| {
        route(
            Some("machine_vm"),
            Reads {
                catalog: || Ok(catalog()),
                signed_in: || Ok(true),
                cloud_machines: || Ok(listed),
                peers: unread_peers,
            },
        )
    };
    assert_eq!(
        with(json!({"machines": [{"machine_id": "machine_vm", "title": "other"}]})),
        Ok(Route::Cloud(Machine::Target("machine_vm".into())))
    );
    assert_eq!(code(with(json!({"machines": []}))), "chat_target.unavailable");
    let two = json!({"machines": [{"machine_id": "a", "title": "dev"},
                                  {"machine_id": "b", "title": "dev"}]});
    assert_eq!(code(with(two)), "chat_target.unavailable");
}

/// `cmux chat PROMPT` is a start, like `cmux chat new PROMPT`; the other chat verbs are not.
#[test]
fn a_bare_prompt_is_a_start() {
    assert_eq!(start_words(&words(&["fix the tests"])), Some(&words(&["fix the tests"])[..]));
    assert_eq!(start_words(&words(&["new", "hi"])), Some(&words(&["hi"])[..]));
    assert_eq!(
        start_words(&words(&["--on", "cloud", "hi"])),
        Some(&words(&["--on", "cloud", "hi"])[..])
    );
    assert_eq!(start_words(&[]), Some(&[][..]));
    assert_eq!(start_words(&words(&["send", "x"])), None);
    assert_eq!(start_words(&words(&["list"])), None);
}

/// A chat here keeps the global options wherever they were typed, and runs `agents chat new`.
#[test]
fn a_chat_here_keeps_the_globals_typed_after_chat() {
    let here = |args: &[&str]| {
        let (mut global, command) = super::super::parse_globals(&words(args)).ok().unwrap();
        let rest = start_words(&command[1..]).unwrap();
        let lifted =
            super::super::cloud_start_chat::lift_output_of(rest, &mut global.output, TAKES_VALUE);
        let Parsed::Run(start) = parse(&lifted, None).unwrap() else { panic!("help") };
        here_words(&global_words(&global), &start).unwrap()
    };
    assert_eq!(
        here(&["chat", "--prompt", "hi", "--json"]),
        words(&["--json", "agents", "chat", "new", "--", "hi"])
    );
    assert_eq!(
        here(&["chat", "hi", "--socket", "/s"]),
        words(&["--socket", "/s", "agents", "chat", "new", "--", "hi"])
    );
    assert_eq!(
        here(&["--socket", "/s", "chat", "new", "hi"]),
        words(&["--socket", "/s", "agents", "chat", "new", "--", "hi"])
    );
    // After `--`, an output flag is the prompt.
    assert_eq!(here(&["chat", "--", "--json"]), words(&["agents", "chat", "new", "--", "--json"]));
}

/// Signed out, a `vm:` target says to sign in, not that the VM is unknown.
#[test]
fn a_vm_target_signed_out_says_to_sign_in() {
    let reads = Reads {
        catalog: || -> Result<Value, Value> { panic!("catalog") },
        signed_in: || Ok(false),
        peers: unread_peers,
        cloud_machines: || Ok(json!({"account": {"signed_in": false}, "machines": []})),
    };
    assert_eq!(code(route(Some("vm:dev"), reads)), "chat_target.signed_out");
}

/// The app that cannot give its list (this build has no such command, the app is closed) says why,
/// for every target that needs the sign-in. Read as "signed out" it sent signed-in people to
/// `cmux login`.
#[test]
fn a_list_the_app_could_not_give_is_its_own_reason_never_signed_out() {
    let why = json!({"code": "socket.unreachable", "message": "the app is closed", "details": {}});
    let reads = || Reads {
        catalog: || Ok(catalog()),
        signed_in: || Err(why.clone()),
        cloud_machines: || Err(why.clone()),
        peers: unread_peers,
    };
    for on in ["cloud", "vm", "vm:dev", "machine_vm"] {
        assert_eq!(route(Some(on), reads()), Err(why.clone()), "{on}");
    }
    let picked = start(&["--on", "cloud", "--environment", "staging-db", "go"]);
    assert_eq!(route_start(&picked, reads()), Err(why.clone()));
    // Only the list itself says signed out.
    let account = |signed_in: Value| json!({"account": signed_in, "machines": []});
    assert!(!super::super::cloud_start_chat::sign_in::lists_signed_in(&account(
        json!({"signed_in": false})
    )));
    assert!(super::super::cloud_start_chat::sign_in::lists_signed_in(&account(
        json!({"signed_in": true})
    )));
}

/// An app with no handler for the Cloud list says what works instead; every other error, another
/// `unavailable` included, keeps its own words.
#[test]
fn only_the_missing_handler_becomes_start_here_then_move() {
    use super::super::cloud_start_chat::sign_in::no_cloud_start_here;
    // The answer of a running app, as `cmux cloud list-machines --json` prints it.
    let reason = "This build has no handler for the Cloud action `cloudListMachines`, so it can't \
                  run. Report that action name.";
    let missing = json!({
        "code": "unavailable", "details": {}, "retryable": false,
        "message": format!("cloudListMachines unavailable: {reason}"),
        "data": {"action": "cloudListMachines", "not_run": true, "reason": reason, "state": "rejected"},
    });
    let said = no_cloud_start_here(missing.clone());
    assert_eq!(
        said["message"],
        "This version of cmux can't start a chat in Cloud from the command line yet. Start it \
         here, then run `cmux chat move SESSION_ID --on cloud`."
    );
    assert_eq!((&said["code"], &said["data"]), (&missing["code"], &missing["data"]));
    for other in [
        json!({"code": "unavailable", "message": "the app is not connected"}),
        json!({"code": "unavailable", "message": "not in this context",
               "data": {"action": "cloudListMachines", "requires": ["account"]}}),
        json!({"code": "unavailable", "message": "offline",
               "data": {"action": "cloudListMachines", "reason": "You are offline."}}),
        json!({"code": "timeout", "message": "late", "data": {"action": "cloudListMachines"}}),
        json!({"code": "step.failed", "message": reason}),
    ] {
        assert_eq!(no_cloud_start_here(other.clone()), other);
    }
}

/// `cmux config set on …` sets the key `cmux chat` reads: the `on` alias (cli/command/settings.rs,
/// built on every platform) names [`super::TARGET_SETTING`].
#[test]
fn the_on_alias_is_the_chat_target_setting() {
    assert_eq!(super::super::command::resolve_alias("on"), super::TARGET_SETTING);
}

/// `cmux chat --socket <daemon socket>` reads `chat.on` from the app that owns that daemon, the
/// app the chat itself reaches, not nowhere: `--socket` naming a daemon is `socket.wrong_kind` to
/// the app connection (#37485's review at ca9748e1, F1; #37663).
#[test]
fn a_daemon_socket_reads_the_setting_from_its_owning_app() {
    let wrong_kind = || Err(json!({ "code": "socket.wrong_kind", "message": "a daemon socket" }));
    let (owner, _app) = std::os::unix::net::UnixStream::pair().unwrap();
    assert!(setting_stream(wrong_kind, || Ok(owner)).is_some());
    // Another failure (no app, an unreachable socket) reads nothing; the owner is not asked.
    let unreachable = || Err(json!({ "code": "socket.unreachable", "message": "gone" }));
    assert!(
        setting_stream(unreachable, || -> Result<_, String> { panic!("asked the owner") })
            .is_none()
    );
    // A socket that is the app's is read as named.
    let (named, _app) = std::os::unix::net::UnixStream::pair().unwrap();
    assert!(
        setting_stream(|| Ok(named), || -> Result<_, String> { panic!("asked the owner") })
            .is_some()
    );
}

/// acpmux's peers: an ssh peer, and the machines only the mesh hub reaches.
fn hub() -> Vec<Value> {
    vec![
        json!({"name": "box", "connected": true, "state": "connected"}),
        json!({"name": "studio", "connected": true, "state": "connected", "via": "hub"}),
        json!({"name": "mini-2", "connected": true, "state": "connected", "via": "hub"}),
    ]
}

/// The account's joined machines, as `cmux machine list` shows them.
fn joined_rows() -> Vec<Value> {
    vec![
        json!({"kind": "joined", "id": "m_studio", "name": "studio", "hostname": "studio",
               "state": "online"}),
        // Labelled: the hub knows it by its hostname.
        json!({"kind": "joined", "id": "m_desk", "name": "Desk Mac", "hostname": "mini-2",
               "state": "offline"}),
        json!({"kind": "joined", "id": "m_attic", "name": "attic", "hostname": "attic",
               "state": "offline"}),
        json!({"kind": "joined", "id": "m_old", "name": "old", "hostname": "old",
               "state": "revoked"}),
        json!({"kind": "joined", "id": "m_twin_a", "name": "twin-j", "hostname": "twin-a",
               "state": "online"}),
        json!({"kind": "joined", "id": "m_twin_b", "name": "twin-j", "hostname": "twin-b",
               "state": "online"}),
    ]
}

/// `route_or_joined` with the device fixtures and the joined machines; `rows` None: the
/// account's list could not be read.
fn on_joined(on: &str, rows: Option<Vec<Value>>) -> Result<Route, Value> {
    route_or_joined(
        Some(on),
        || {
            route(
                Some(on),
                Reads {
                    catalog: || Ok(catalog()),
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources { hub, rows: || rows.ok_or_else(|| "not signed in".to_owned()) },
    )
}

fn joined_at(id: Option<&str>, name: &str, host: &str) -> Result<Route, Value> {
    Ok(Route::Joined(JoinedMachine {
        id: id.map(str::to_owned),
        name: name.to_owned(),
        host: host.to_owned(),
        carrier: Carrier::Hub,
    }))
}

/// A machine acpmux reaches itself, as `--on` resolves it.
fn peer_at(host: &str) -> Result<Route, Value> {
    Ok(Route::Joined(JoinedMachine {
        id: None,
        name: host.to_owned(),
        host: host.to_owned(),
        carrier: Carrier::Peer,
    }))
}

/// A joined machine is found by its name, the hub's host name, or `joined:ID`, with no ssh.
#[test]
fn a_joined_machine_is_a_chat_target_by_name_or_id() {
    // By name: the account's list is read even though the hub lists it (it decides).
    let read = Cell::new(false);
    let by_hub = route_or_joined(
        Some("studio"),
        || {
            route(
                Some("studio"),
                Reads {
                    catalog: || Ok(catalog()),
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources {
            hub,
            rows: || -> Result<Vec<Value>, String> {
                read.set(true);
                Ok(joined_rows())
            },
        },
    );
    assert_eq!(by_hub, joined_at(Some("m_studio"), "studio", "studio"));
    assert!(read.get(), "the account's list decides, not the hub's");
    // By its account id, and by its label: the hub's host name is the hostname.
    assert_eq!(
        on_joined("joined:m_studio", Some(joined_rows())),
        joined_at(Some("m_studio"), "studio", "studio")
    );
    assert_eq!(
        on_joined("Desk Mac", Some(joined_rows())),
        joined_at(Some("m_desk"), "Desk Mac", "mini-2")
    );
    // The account calls it offline, but the hub lists it now: the hub's word is newer.
    assert_eq!(
        on_joined("joined:m_desk", Some(joined_rows())),
        joined_at(Some("m_desk"), "Desk Mac", "mini-2")
    );
    // Without the account's list, a name the hub lists is refused as unverified
    // (`a_machine_only_the_hub_lists_is_refused_when_the_account_cannot_be_read`).
    assert_eq!(code(on_joined("mini-2", None)), "chat_target.unverified");
}

/// An offline or revoked joined machine is refused with what to do; nothing starts.
#[test]
fn an_offline_or_revoked_joined_machine_is_refused_clearly() {
    let offline = on_joined("attic", Some(joined_rows())).unwrap_err();
    assert_eq!(offline["code"], "chat_target.unavailable");
    assert_eq!(offline["retryable"], true);
    assert!(offline["message"].as_str().unwrap().contains("attic is offline"), "{offline}");
    assert!(offline["details"]["next"].as_str().unwrap().contains("machine doctor attic"));
    assert_eq!(code(on_joined("joined:m_attic", Some(joined_rows()))), "chat_target.unavailable");

    let revoked = on_joined("old", Some(joined_rows())).unwrap_err();
    assert_eq!(revoked["code"], "chat_target.revoked");
    assert!(revoked["message"].as_str().unwrap().contains("old was revoked"), "{revoked}");
    assert!(revoked["details"]["next"].as_str().unwrap().contains("cmux machine add"));
    assert_eq!(code(on_joined("joined:m_old", Some(joined_rows()))), "chat_target.revoked");
}

/// Unknown, ambiguous and unread joined machines keep a refusal that says what to run next;
/// the catalog's devices and refusals win over a joined machine.
#[test]
fn joined_lookups_never_guess() {
    assert_eq!(code(on_joined("joined:m_gone", Some(joined_rows()))), "chat_target.unknown_device");
    assert_eq!(code(on_joined("joined:", Some(joined_rows()))), "chat_target.unknown_device");
    // Not joined and not a device: the catalog's own refusal.
    assert_eq!(code(on_joined("nowhere", Some(joined_rows()))), "chat_target.unknown_device");
    assert_eq!(code(on_joined("twin-j", Some(joined_rows()))), "chat_target.ambiguous_device");
    // `joined:ID` without the account's list says why it could not be read.
    let unread = on_joined("joined:m_studio", None).unwrap_err();
    assert_eq!(unread["code"], "chat_target.unknown_device");
    assert!(unread["message"].as_str().unwrap().contains("not signed in"), "{unread}");
    // A catalog device runs as before; an ssh device no joined machine names keeps no_route.
    assert_eq!(on_joined("machine_mac", Some(joined_rows())), Ok(Route::Here));
    assert_eq!(code(on_joined("machine_box", Some(joined_rows()))), "chat_target.no_route");
    assert_eq!(code(on_joined("machine_term", Some(joined_rows()))), "chat_target.not_permitted");
    // Reserved selectors never become a joined machine.
    assert_eq!(on_joined("here", Some(joined_rows())), Ok(Route::Here));
}

/// A device the catalog lists but the CLI had no route to (no_route) starts through acpmux when
/// a joined machine has that name: the e2e's `cmux chat --on DEVICE` case.
#[test]
fn a_catalog_device_without_a_route_is_its_joined_machine() {
    let catalog = || {
        Ok(json!([{"id": "machine_studio", "name": "studio", "origin": "server",
                   "status": "running", "capabilities": ["agent_session"]}]))
    };
    let found = route_or_joined(
        Some("studio"),
        || {
            route(
                Some("studio"),
                Reads {
                    catalog,
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources { hub, rows: || Ok(joined_rows()) },
    );
    assert_eq!(found, joined_at(Some("m_studio"), "studio", "studio"));
}

/// The acpmux start: `session start NAME --machine HOST`, with the harness and folder.
#[test]
fn a_joined_start_is_acpmuxs_mesh_start() {
    let machine = JoinedMachine {
        id: Some("m_desk".into()),
        name: "Desk Mac".into(),
        host: "mini-2".into(),
        carrier: Carrier::Hub,
    };
    // A joined machine has no Cloud environment to pick: refused, never dropped.
    let in_env = start(&["--on", "Desk Mac", "--environment", "env_1", "go"]);
    assert!(in_environment(&in_env, Route::Joined(machine.clone())).is_err());
    let plain = start(&["--on", "Desk Mac", "Run the tests"]);
    assert_eq!(
        joined::start_words(&plain, &machine, "run-the-tests-abcd").unwrap(),
        words(&["session", "start", "run-the-tests-abcd", "--machine", "mini-2", "--json"])
    );
    let full = start(&["--on", "x", "--agent", "codex", "--model", "gpt-6", "--cwd", "/w", "go"]);
    assert_eq!(
        joined::start_words(&full, &machine, "n").unwrap(),
        words(&[
            "session",
            "start",
            "n",
            "--machine",
            "mini-2",
            "-m",
            "codex/gpt-6",
            "--cwd",
            "/w",
            "--json"
        ])
    );
    // hq#11835 row 6: --wait waits on a joined machine too (it was refused); a bad --timeout,
    // or one with no --wait, is still refused before anything starts.
    assert_eq!(
        joined::start_words(&start(&["--wait", "--timeout", "60", "go"]), &machine, "n").unwrap(),
        words(&["session", "start", "n", "--machine", "mini-2", "--json"])
    );
    assert!(joined::start_words(&start(&["--timeout", "60", "go"]), &machine, "n").is_err());
    assert!(
        joined::start_words(&start(&["--wait", "--timeout", "0", "go"]), &machine, "n").is_err()
    );
    // The name: --name, else a few words of the prompt and four letters.
    assert_eq!(joined::chat_name(&plain, "abcd"), "run-the-tests-abcd");
    assert_eq!(joined::chat_name(&start(&["--name", "lane-a", "go"]), "abcd"), "lane-a");
    assert_eq!(joined::chat_name(&start(&[]), "abcd"), "chat-abcd");
    assert_eq!(joined::chat_name(&start(&["-"]), "abcd"), "chat-abcd");
}

/// The start's receipt: delivered means the chat runs there.
#[test]
fn a_joined_start_settles_on_its_receipt() {
    assert_eq!(joined::settled(&json!({"state": "queued"})), Settled::Pending);
    assert_eq!(joined::settled(&json!({"state": "leased"})), Settled::Pending);
    assert_eq!(joined::settled(&json!({"state": "delivered", "detail": "s1"})), Settled::Started);
    assert_eq!(
        joined::settled(&json!({"state": "refused", "detail": "no harness"})),
        Settled::Refused("refused: no harness".into())
    );
}

#[test]
fn a_chat_here_takes_a_repository() {
    let parsed = start(&["--repo", "https://gitlab.com/gitlab-org/gitlab-test", "hi"]);
    let repo = parsed.repo.unwrap();
    assert_eq!((repo.host.as_str(), repo.name.as_str()), ("gitlab.com", "gitlab-test"));
    assert!(parse(&words(&["--repo", "nope"]), None).is_err());
    assert!(parse(&words(&["--repo", "o/n", "--repo", "o/m"]), None).is_err());
    assert!(TAKES_VALUE.contains(&"--repo"));
    // The local start matrix reads the usage block for `[--repo` (hq local_chat_probe.py takes_repo).
    assert!(USAGE.get().split("\n\n").next().unwrap().contains("[--repo URL]"));
    for on in ["cloud", "vm", "vm:new", "vm:dev"] {
        assert!(names_cloud(on), "{on}");
    }
    assert!(!names_cloud("here") && !names_cloud("studio-mac"));
    // Checked before anything is cloned: a bad wait, and `agents chat new`'s own refusals.
    assert!(here_preflight(&start(&["--repo", "o/n", "hi"])).is_ok());
    assert!(here_preflight(&start(&["--repo", "o/n", "--wait", "--timeout", "0", "hi"])).is_err());
    assert!(here_preflight(&start(&["--repo", "o/n", "--attach", "/tmp/note.txt"])).is_err());
    assert!(here_preflight(&start(&["--repo", "o/n", "--cwd", "rel", "hi"])).is_err());
}

/// A fake app for the `chat.on` read: every `settings.get` gets the next of `answers` after its
/// delay, and a plain `ping` on its own connection (the liveness probe) gets `PONG` at once while
/// the app is up. Joins to the `settings.get` requests it read.
fn slow_app(
    answers: Vec<(Duration, Value)>,
) -> (std::path::PathBuf, App, cmux_unix_socket::TestDir) {
    use std::io::{BufRead as _, BufReader, Write as _};
    use std::sync::{Arc, Mutex};
    let dir = cmux_unix_socket::short_test_dir("cmux-chat-on");
    let socket = dir.path().join("app.sock");
    let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
    let answers = Arc::new(Mutex::new(answers.into_iter()));
    let seen = Arc::new(Mutex::new(Vec::new()));
    let answered = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (done, stop) = std::sync::mpsc::channel::<()>();
    let app = {
        let seen = Arc::clone(&seen);
        let answered = Arc::clone(&answered);
        std::thread::spawn(move || {
            listener.set_nonblocking(true).unwrap();
            let mut served = Vec::new();
            loop {
                if !matches!(stop.try_recv(), Err(std::sync::mpsc::TryRecvError::Empty)) {
                    break;
                }
                let Ok((stream, _)) = listener.accept() else {
                    std::thread::sleep(Duration::from_millis(5));
                    continue;
                };
                stream.set_nonblocking(false).unwrap();
                let (answers, seen, answered) =
                    (Arc::clone(&answers), Arc::clone(&seen), Arc::clone(&answered));
                served.push(std::thread::spawn(move || {
                    let mut reader = BufReader::new(stream.try_clone().unwrap());
                    let mut writer = stream;
                    let mut line = String::new();
                    while reader.read_line(&mut line).unwrap_or(0) > 0 {
                        if line.trim() == "ping" {
                            let _ = writer.write_all(b"PONG\n");
                            return;
                        }
                        let request: Value = serde_json::from_str(&line).unwrap();
                        line.clear();
                        seen.lock().unwrap().push(request);
                        let Some((delay, answer)) = answers.lock().unwrap().next() else { return };
                        std::thread::sleep(delay);
                        answered.store(true, std::sync::atomic::Ordering::SeqCst);
                        if writeln!(writer, "{answer}").is_err() {
                            return;
                        }
                    }
                }));
            }
            for one in served {
                let _ = one.join();
            }
            seen.lock().unwrap().clone()
        })
    };
    (socket, App { done, app, answered }, dir)
}

/// A running [`slow_app`]; [`finish`] stops it.
struct App {
    done: std::sync::mpsc::Sender<()>,
    app: std::thread::JoinHandle<Vec<Value>>,
    /// Set just before the app writes an answer to an ask (not a `PONG`).
    answered: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

fn connected(socket: &std::path::Path) -> std::os::unix::net::UnixStream {
    std::os::unix::net::UnixStream::connect(socket).unwrap()
}

/// Stops `app` and gives back the `settings.get` requests it read.
fn finish(app: App) -> Vec<Value> {
    drop(app.done);
    app.app.join().unwrap()
}

/// The `chat.on` setting decides where the chat runs, so a live app that is only slow is waited
/// for: one that answers after 2 s (20 read windows) is still the setting. With the old 1.5 s hard
/// deadline the read was no setting, and a person's Cloud setting started the chat here.
#[test]
fn a_slow_live_app_still_names_the_chat_target() {
    let value = json!({ "ok": true, "result": { "value": "vm:new" } });
    let (socket, app, _dir) = slow_app(vec![(Duration::from_millis(2_000), value)]);
    let read =
        read_setting(&mut connected(&socket), Duration::from_millis(100), Duration::from_secs(30));
    let seen = finish(app);
    assert_eq!(read, Ok(Some("vm:new".to_owned())));
    assert_eq!(seen.len(), 1, "one ask, never resent while the app answered pings: {seen:?}");
    // The read catches up with the daemon first, so a value `cmux config set on` just wrote is read.
    assert_eq!(seen[0]["params"], json!({ "path": "chat.on", "after": "sync" }), "{seen:?}");
}

/// The app's own request deadline passing on a loaded host (`timeout`, `busy`) is asked again
/// while the app lives, until it answers.
#[test]
fn an_app_that_refuses_while_busy_is_asked_again() {
    let busy = json!({ "ok": false, "error": { "code": "timeout", "message": "no reply within 2.0 seconds" } });
    let value = json!({ "ok": true, "result": { "value": "cloud" } });
    let answers = vec![
        (Duration::ZERO, busy.clone()),
        (Duration::ZERO, busy.clone()),
        (Duration::ZERO, json!({ "ok": false, "error": { "code": "busy", "message": "busy" } })),
        (Duration::ZERO, busy),
        (Duration::ZERO, value),
    ];
    let (socket, app, _dir) = slow_app(answers);
    let read =
        read_setting(&mut connected(&socket), Duration::from_millis(50), Duration::from_secs(30));
    finish(app);
    assert_eq!(read, Ok(Some("cloud".to_owned())));
}

/// An app that keeps refusing past the whole wait starts nothing: the answer is a retryable
/// error, not a chat started here when the person's setting may name a Cloud VM. The read window
/// (how long before the app's liveness ping) is 250 ms: with 50 ms, a refusal or a `PONG` a loaded
/// host held past it read as an app that is gone (no setting), 1 run in 5 at 32 test threads.
#[test]
fn an_app_that_never_answers_starts_nothing() {
    let busy = json!({ "ok": false, "error": { "code": "timeout", "message": "no reply" } });
    let answers = (0..200).map(|_| (Duration::from_millis(10), busy.clone())).collect();
    let (socket, app, _dir) = slow_app(answers);
    let read = read_setting(
        &mut connected(&socket),
        Duration::from_millis(250),
        Duration::from_millis(600),
    );
    finish(app);
    let error = read.unwrap_err();
    assert_eq!(error["code"], "app.setting_unanswered", "{error}");
    assert_eq!(error["retryable"], true, "{error}");
}

/// An app that answers its liveness ping but never this ask is held to the whole wait: the read
/// gives up at `total` with `app.setting_unanswered`, not when (or if) the app replies. Before, a
/// pending ask waited as long as pings were answered, so `cmux chat` could hang forever.
///
/// The app answers at 3 s; the read must end before that answer, which is the event this checks
/// (`returned` is set before the app writes). Its windows are 250 ms within a 1 s wait (three
/// pings): with 50 ms, a `PONG` a loaded host held past one window read as an app that is gone (no
/// setting), 2 runs in 5 at 32 test threads; and a 2 s bound on the read's time is gone.
#[test]
fn an_app_that_answers_pings_but_not_the_ask_is_held_to_the_wait() {
    let value = json!({ "ok": true, "result": { "value": "cloud" } });
    let (socket, app, _dir) = slow_app(vec![(Duration::from_secs(3), value)]);
    let read =
        read_setting(&mut connected(&socket), Duration::from_millis(250), Duration::from_secs(1));
    let answered_meanwhile = app.answered.load(std::sync::atomic::Ordering::SeqCst);
    finish(app);
    let error = read.unwrap_err();
    assert_eq!(error["code"], "app.setting_unanswered", "{error}");
    assert_eq!(error["retryable"], true, "{error}");
    assert!(!answered_meanwhile, "the read waited for the app's answer, not the 1 s wait");
}

/// A refusal that will not pass (an app with no `settings.get`) and an unset key are no setting.
#[test]
fn a_refused_or_unset_setting_is_no_setting() {
    let unknown = json!({ "ok": false, "error": { "code": "method_not_found", "message": "no" } });
    let (socket, app, _dir) = slow_app(vec![(Duration::ZERO, unknown)]);
    assert_eq!(
        read_setting(&mut connected(&socket), Duration::from_millis(50), Duration::from_secs(30)),
        Ok(None)
    );
    finish(app);
    let unset = json!({ "ok": true, "result": { "value": null } });
    let (socket, app, _dir) = slow_app(vec![(Duration::ZERO, unset)]);
    assert_eq!(
        read_setting(&mut connected(&socket), Duration::from_millis(50), Duration::from_secs(30)),
        Ok(None)
    );
    finish(app);
}

/// `cmux chat --on studio` used to refuse every machine but this Mac and a Cloud VM
/// (`chat_target.no_route`, "the CLI cannot start one there yet"), though New Agent Chat starts
/// chats on the machines it lists. Now a name the catalog does not route is the acpmux peer of
/// that exact name, as the composer's Environment picker starts one.
#[test]
fn a_machine_new_agent_chat_lists_is_a_peer_route() {
    // Not in the catalog: the peer.
    assert_eq!(at("studio", true), Ok(Route::Peer("studio".into())));
    assert_eq!(at("old", true), Ok(Route::Peer("old".into())), "no state: connected decides");
    // In the catalog with no route of its own, and a peer by that name: the peer.
    assert_eq!(at("box", true), Ok(Route::Peer("box".into())));
    // Named by its catalog id, which no peer has: still no route, and the message says why.
    let by_id = at("machine_box", true).unwrap_err();
    assert_eq!(by_id["code"], "chat_target.no_route");
    assert!(by_id["message"].as_str().unwrap().contains("New Agent Chat lists"), "{by_id}");
    // A peer not connected now: refused with its state, to retry.
    let napping = at("napping", true).unwrap_err();
    assert_eq!(
        (napping["code"].as_str(), napping["retryable"].as_bool()),
        (Some("chat_target.unavailable"), Some(true))
    );
    assert!(napping["message"].as_str().unwrap().contains("reconnecting"), "{napping}");
    // A machine only the hub reaches is no peer a chat starts on.
    assert_eq!(code(at("far", true)), "chat_target.no_route");
    // This Mac, a Cloud VM and a device's own refusal never become a peer.
    assert_eq!(at("local", true), Ok(Route::Here));
    assert_eq!(at("dev", true), Ok(Route::Cloud(Machine::Target("vm-dev".into()))));
    assert_eq!(code(at("machine_term", true)), "chat_target.not_permitted");
    assert_eq!(code(at("twin", true)), "chat_target.ambiguous_device");
    // Neither a device nor a peer.
    assert_eq!(code(at("nowhere", true)), "chat_target.unknown_device");
    // The peers cannot be read: the catalog's refusal, saying so.
    let unread = route(
        Some("studio"),
        Reads {
            catalog: || Ok(catalog()),
            signed_in: || Ok(true),
            cloud_machines: || Ok(listed()),
            peers: || Err("no acpmux".to_owned()),
        },
    )
    .unwrap_err();
    assert_eq!(unread["code"], "chat_target.unknown_device");
    assert_eq!(unread["details"]["peers_unread"], "no acpmux");
}

/// A chat on a peer is `agents chat new --peer PEER` with the start's settings; what it cannot
/// take is refused, never dropped.
#[test]
fn a_peer_chat_is_agents_chat_new_with_the_peer() {
    let go = start(&["--on", "studio", "--agent", "codex", "--cwd", "/srv/app", "go"]);
    assert_eq!(
        peer_words(&words(&["--json"]), &go, "studio").unwrap(),
        words(&[
            "--json",
            "agents",
            "chat",
            "new",
            "--peer",
            "studio",
            "--harness",
            "codex",
            "--cwd",
            "/srv/app",
            "--",
            "go"
        ])
    );
    for refused in [
        &["--on", "studio", "--wait", "go"][..],
        &["--on", "studio", "--from-folder", ".", "go"],
        &["--on", "studio", "--repo", "manaflow-ai/cmux", "go"],
        &["--on", "studio", "--cwd", "relative", "go"],
    ] {
        assert!(peer_words(&[], &start(refused), "studio").is_err(), "{refused:?}");
    }
    let environment = start(&["--on", "studio", "--environment", "env_1", "go"]);
    assert!(in_environment(&environment, Route::Peer("studio".into())).is_err());
}

/// #38355 review F2: the account's list decides before the hub's. A machine revoked on the
/// account that the hub still lists (revocation reaches the hub later) is refused, never
/// started on; so is it by its id.
#[test]
fn a_revoked_machine_the_hub_still_lists_is_refused() {
    let stale_hub = || {
        vec![
            json!({"name": "old", "connected": true, "state": "connected", "via": "hub"}),
            json!({"name": "studio", "connected": true, "state": "connected", "via": "hub"}),
        ]
    };
    for on in ["old", "OLD", "joined:m_old"] {
        let refused = route_or_joined(
            Some(on),
            || {
                route(
                    Some(on),
                    Reads {
                        catalog: || Ok(catalog()),
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: no_peers,
                    },
                )
            },
            Sources { hub: stale_hub, rows: || Ok(joined_rows()) },
        );
        assert_eq!(code(refused), "chat_target.revoked", "--on {on}");
    }
}

/// #38355 review F3: a name matches without regard to case, and the start names the machine
/// as the account (and the hub) spell it: `--on STUDIO` sends `--machine studio`.
#[test]
fn a_joined_machine_named_in_another_case_starts_under_its_own_name() {
    let found = on_joined("STUDIO", Some(joined_rows()));
    assert_eq!(found, joined_at(Some("m_studio"), "studio", "studio"));
    let Ok(Route::Joined(machine)) = found else { unreachable!() };
    let sent = joined::start_words(&start(&["--on", "STUDIO", "go"]), &machine, "n").unwrap();
    assert_eq!(sent, words(&["session", "start", "n", "--machine", "studio", "--json"]));
    // A label in another case: the account's label and the hub's host name.
    assert_eq!(
        on_joined("desk mac", Some(joined_rows())),
        joined_at(Some("m_desk"), "Desk Mac", "mini-2")
    );
}

/// #38355 review F1: `cmux acp` starts with no cmux credential in its environment (the list
/// every `cmux` child is started without), whatever this process has; other variables pass.
#[test]
fn cmux_acp_starts_without_the_cmux_credentials() {
    assert!(crate::devices::CREDENTIAL_ENV.contains(&"CMUX_JOIN"));
    assert!(crate::devices::CREDENTIAL_ENV.contains(&"CMUX_CLOUD_ACCESS_TOKEN"));
    let mut shell = cmux_process::Command::new("/bin/sh");
    shell
        .args([
            "-c",
            r#"printf '{"join":"%s","token":"%s","keep":"%s","argv":"%s"}' "${CMUX_JOIN-unset}" "${CMUX_CLOUD_ACCESS_TOKEN-unset}" "${KEEP_ME-unset}" "$0 $1 $2""#,
        ])
        .env("CMUX_JOIN", "cmj_secret")
        .env("CMUX_CLOUD_ACCESS_TOKEN", "bearer_secret")
        .env("KEEP_ME", "kept");
    let command = joined::acp_command(shell, &["host", "ls"], None);
    let seen = joined::run_acp(command, &["host", "ls"], None, Duration::from_secs(60)).unwrap();
    assert_eq!(seen["join"], "unset", "{seen}");
    assert_eq!(seen["token"], "unset", "{seen}");
    assert_eq!(seen["keep"], "kept", "{seen}");
    assert_eq!(seen["argv"], "acp host ls", "{seen}");
}

/// Chat-move readback 46240282204: `cmux chat move` under a HOME that is not the app's (a CI
/// step's) derived another acpmux home, and `session place` there failed with `Permission
/// denied`. The socket a chat verb names (the app's own) reaches `cmux acp`; none keeps this
/// process's own.
#[test]
fn cmux_acp_reaches_the_socket_the_chat_verb_names() {
    let read = |socket: Option<&std::path::Path>| {
        let mut shell = cmux_process::Command::new("/bin/sh");
        shell
            .args(["-c", r#"printf '{"socket":"%s"}' "${ACPMUX_SOCKET-unset}""#])
            .env("ACPMUX_SOCKET", "/tmp/own.sock");
        let command = joined::acp_command(shell, &["session", "place"], socket);
        joined::run_acp(command, &["session", "place"], None, Duration::from_secs(60)).unwrap()
    };
    let app = std::path::Path::new("/tmp/acpmux-501/app.sock");
    assert_eq!(read(Some(app))["socket"], "/tmp/acpmux-501/app.sock");
    assert_eq!(read(None)["socket"], "/tmp/own.sock");
}

/// The SHIP review's follow-up: a `cmux acp` that never answers is ended at the limit and the
/// answer is `acpmux.timeout`, not a wait with no end.
#[test]
fn a_cmux_acp_that_hangs_ends_with_a_timeout_error() {
    let mut hang = cmux_process::Command::new("/bin/sh");
    hang.args(["-c", "exec sleep 600"]);
    let began = std::time::Instant::now();
    let answer =
        joined::run_acp(hang, &["send", "h/n", "-"], Some("hi"), Duration::from_millis(300));
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "acpmux.timeout", "{error}");
    assert_eq!(error["retryable"], true);
    assert!(began.elapsed() < Duration::from_secs(20), "{:?}", began.elapsed());
}

/// #38355 review 2a: without the account's list nothing says a machine the hub lists is still
/// the person's (the hub may list a revoked one), so it is refused as unverified, never started
/// on with no id.
#[test]
fn a_machine_only_the_hub_lists_is_refused_when_the_account_cannot_be_read() {
    for name in ["mini-2", "Mini-2", "studio"] {
        let refused = on_joined(name, None).unwrap_err();
        assert_eq!(refused["code"], "chat_target.unverified", "{name}: {refused}");
        assert_eq!(refused["retryable"], false);
        let message = refused["message"].as_str().unwrap();
        assert!(message.contains("could not be verified against your account"), "{message}");
        assert!(message.contains("not signed in"), "{message}");
        assert!(refused["details"]["next"].as_str().unwrap().contains("cmux login"), "{refused}");
    }
    // A name neither list names keeps the catalog's own refusal.
    assert_eq!(code(on_joined("nowhere", None)), "chat_target.unknown_device");
}

/// #38355 review 1: the prompt was written before the bound started, so a prompt larger than a
/// pipe to a `cmux acp` that never reads its stdin hung for as long as it ran. It is written
/// inside the bound now: the answer is `acpmux.timeout` at the limit.
#[test]
fn a_large_prompt_to_a_cmux_acp_that_never_reads_ends_with_a_timeout() {
    let mut deaf = cmux_process::Command::new("/bin/sh");
    // Never reads its stdin; ends on its own after 8 s, so the unbounded write ends too.
    deaf.args(["-c", "exec sleep 8"]);
    let prompt = "x".repeat(1 << 20);
    let began = std::time::Instant::now();
    let answer =
        joined::run_acp(deaf, &["send", "h/n", "-"], Some(&prompt), Duration::from_millis(300));
    let elapsed = began.elapsed();
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "acpmux.timeout", "{error}");
    assert!(elapsed < Duration::from_secs(4), "{elapsed:?}");
}

/// A fake `cmux acp`: each call takes `slow` (or its whole limit, when that is shorter, and then
/// times out as [`joined::run_acp`] does); records each call's words and limit.
fn slow_acp<'a>(
    slow: Duration,
    answer: impl Fn(&[&str]) -> Value + 'a,
    calls: &'a std::cell::RefCell<Vec<(String, Duration)>>,
) -> impl FnMut(&[&str], Option<&str>, Duration) -> Result<Value, Value> + 'a {
    move |words, _stdin, limit| {
        calls.borrow_mut().push((words.join(" "), limit));
        if limit < slow {
            std::thread::sleep(limit);
            return Err(json!({"code": "acpmux.timeout", "retryable": true}));
        }
        std::thread::sleep(slow);
        Ok(answer(words))
    }
}

/// #38355 review 3: each `cmux acp` call of a start had its own 120 s and the receipt loop
/// checked the deadline only between reads, so a start could take 360 s under an error that
/// said 120 s. One deadline bounds them all now: two calls of 0.9 s under a 1 s deadline end
/// at the deadline, the second given only what was left.
#[test]
fn two_slow_calls_end_at_the_one_start_deadline() {
    let calls = std::cell::RefCell::new(Vec::new());
    let pending = |words: &[&str]| {
        if words.first() == Some(&"session") && words.get(1) == Some(&"start") {
            json!({"messageId": "m1", "state": "queued"})
        } else {
            json!({"state": "queued"})
        }
    };
    let steps = joined::Steps {
        words: &["session", "start", "n", "--machine", "studio", "--json"],
        target: "studio/n",
        prompt: Some("go"),
        receipt: true,
    };
    let limit = Duration::from_secs(1);
    let began = std::time::Instant::now();
    let answer = joined::start_chat(
        &steps,
        limit,
        Duration::from_millis(10),
        slow_acp(Duration::from_millis(900), pending, &calls),
    );
    let elapsed = began.elapsed();
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "chat_target.unavailable", "{error}");
    assert!(error["message"].as_str().unwrap().contains("after 1s"), "{error}");
    assert!(elapsed < limit + Duration::from_millis(300), "{elapsed:?} for a {limit:?} deadline");
    let calls = calls.into_inner();
    assert!(calls.len() >= 2, "{calls:?}");
    assert!(calls.iter().skip(1).all(|(_, left)| *left < Duration::from_millis(200)), "{calls:?}");
}

/// #38355 review 4: a first prompt whose send timed out answered `retryable: true`, but it may
/// have been delivered, so a retry sent it twice. It is not retryable now, and says which
/// prompt id to look for. The send waits only for acceptance (`--no-wait`): a peer link's
/// `--wait` waits for the whole turn.
#[test]
fn a_first_prompt_not_confirmed_in_time_is_not_retryable() {
    let calls = std::cell::RefCell::new(Vec::new());
    let started = |words: &[&str]| {
        if words.first() == Some(&"send") {
            json!({"deliveryId": "mesh:1", "status": "queued"})
        } else {
            json!({"messageId": "m1", "state": "delivered", "detail": "s1"})
        }
    };
    let steps = joined::Steps {
        words: &["session", "start", "n", "--machine", "studio", "--json"],
        target: "studio/n",
        prompt: Some("go"),
        receipt: true,
    };
    // The start answers at once; the send takes longer than the deadline.
    let mut acp = slow_acp(Duration::ZERO, started, &calls);
    let mut slow_send = |words: &[&str], stdin: Option<&str>, limit: Duration| {
        if words.first() == Some(&"send") {
            std::thread::sleep(limit);
            return Err(json!({"code": "acpmux.timeout", "retryable": true}));
        }
        acp(words, stdin, limit)
    };
    let answer = joined::start_chat(
        &steps,
        Duration::from_millis(500),
        Duration::from_millis(10),
        &mut slow_send,
    );
    let error = answer.unwrap_err();
    assert_eq!(error["code"], "acpmux.timeout", "{error}");
    assert_eq!(error["retryable"], false, "{error}");
    assert!(error["message"].as_str().unwrap().contains("do not send it again"), "{error}");
    assert!(
        error["details"]["prompt_id"].as_str().is_some_and(|id| id.starts_with("cmux-chat-")),
        "{error}"
    );
    // Accepted once queued, never after the turn; queued behind a running turn.
    let words = joined::send_words("studio/n", "cmux-chat-0001");
    assert!(words.iter().any(|word| word == "--no-wait"), "{words:?}");
    assert!(words.iter().any(|word| word == "--no-steer"), "{words:?}");
    assert!(!words.iter().any(|word| word == "--wait"), "{words:?}");
    let id = words.iter().position(|word| word == "--prompt-id").unwrap();
    assert_eq!(words[id + 1], "cmux-chat-0001");
    // Started, then sent: both answers.
    let calls = std::cell::RefCell::new(Vec::new());
    let (receipt, sent) = joined::start_chat(
        &steps,
        Duration::from_secs(5),
        Duration::from_millis(10),
        slow_acp(Duration::ZERO, started, &calls),
    )
    .unwrap();
    assert_eq!(receipt["detail"], "s1");
    assert_eq!(sent.unwrap()["status"], "queued");
}

/// acpmux's peers as `acp host ls` lists them on a person's laptop: ssh peers added with
/// `acpmux machine add` (no `via`), one down, and a machine only the hub reaches.
fn laptop_peers() -> Vec<Value> {
    vec![
        json!({"name": "gcp-agent-lane-3", "carrier": "ssh", "connected": true,
               "state": "connected"}),
        json!({"name": "cosmic-gray", "carrier": "ssh", "connected": false, "state": "down",
               "error": "ssh: connect to host cosmic-gray port 22: Operation timed out"}),
        json!({"name": "gcp-agent-lane-6", "connected": true, "state": "connected",
               "via": "hub"}),
    ]
}

/// `route_or_joined` on the laptop: no catalog device has these names, and the account's list
/// must not be needed for a machine acpmux reaches itself.
fn on_laptop(on: &str, rows: impl FnOnce() -> Result<Vec<Value>, String>) -> Result<Route, Value> {
    route_or_joined(
        Some(on),
        || {
            route(
                Some(on),
                Reads {
                    catalog: || Ok(catalog()),
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources { hub: laptop_peers, rows },
    )
}

/// hq#11835 row 2: `acpmux machine add gcp-agent-lane-3` made it `connected` in `acpmux machine
/// ls`, with sessions listed as gcp-agent-lane-3/NAME, but `cmux chat --on gcp-agent-lane-3`
/// answered `chat_target.unknown_device` ("no connected device has the id gcp-agent-lane-3"):
/// only a machine joined through the hub was a target. Every machine acpmux reaches is one
/// now, by its acpmux name in any case, with no sign-in.
#[test]
fn a_machine_acpmux_reaches_itself_is_a_chat_target() {
    let unread = || -> Result<Vec<Value>, String> { panic!("read the account's list") };
    assert_eq!(on_laptop("gcp-agent-lane-3", unread), peer_at("gcp-agent-lane-3"));
    assert_eq!(on_laptop("GCP-Agent-Lane-3", unread), peer_at("gcp-agent-lane-3"));
    // Signed out, it still starts: nothing about it is the account's.
    let signed_out = || Err("not signed in".to_owned());
    assert_eq!(on_laptop("gcp-agent-lane-3", signed_out), peer_at("gcp-agent-lane-3"));
    // A peer acpmux cannot reach now is refused as retryable, saying why and what to run.
    let down = on_laptop("cosmic-gray", unread).unwrap_err();
    assert_eq!(down["code"], "chat_target.unavailable", "{down}");
    assert_eq!(down["retryable"], true);
    let message = down["message"].as_str().unwrap();
    assert!(message.contains("acpmux cannot reach cosmic-gray now"), "{message}");
    assert!(message.contains("Operation timed out"), "{message}");
    assert!(down["details"]["next"].as_str().unwrap().contains("machine status cosmic-gray"));
    // A machine only the hub lists still takes the account's check (unverified signed out).
    assert_eq!(code(on_laptop("gcp-agent-lane-6", signed_out)), "chat_target.unverified");
    // `joined:ID` never names a peer, and a name nothing lists keeps the catalog's refusal.
    assert_eq!(
        code(on_laptop("joined:gcp-agent-lane-3", signed_out)),
        "chat_target.unknown_device"
    );
    assert_eq!(code(on_laptop("nowhere", || Ok(Vec::new()))), "chat_target.unknown_device");
    // The fixtures' `box` is an ssh peer and a catalog device with no CLI route: acpmux starts it.
    let found = route_or_joined(
        Some("box"),
        || {
            route(
                Some("box"),
                Reads {
                    catalog: || Ok(catalog()),
                    signed_in: || Ok(true),
                    cloud_machines: || Ok(listed()),
                    peers: no_peers,
                },
            )
        },
        Sources { hub, rows: || Ok(joined_rows()) },
    );
    assert!(matches!(found, Ok(Route::Joined(JoinedMachine { carrier: Carrier::Peer, .. }))));
}

/// The start on a peer is acpmux's own `new --machine HOST`, detached, with the harness and
/// folder; it answers once the session runs, so no receipt is read.
#[test]
fn a_peer_start_is_acpmuxs_new_on_that_machine() {
    let Ok(Route::Joined(machine)) = peer_at("gcp-agent-lane-3") else { unreachable!() };
    assert_eq!(machine.placement(), "peer:gcp-agent-lane-3");
    let full = start(&["--on", "x", "--agent", "codex", "--model", "gpt-6", "--cwd", "/w", "go"]);
    assert_eq!(
        joined::start_words(&full, &machine, "n").unwrap(),
        words(&[
            "new",
            "--machine",
            "gcp-agent-lane-3",
            "-n",
            "n",
            "-d",
            "-m",
            "codex/gpt-6",
            "--cwd",
            "/w",
            "--json"
        ])
    );
    let calls = std::cell::RefCell::new(Vec::new());
    let answers = |words: &[&str]| match words.first() {
        Some(&"new") => json!({"sessionId": "s-1", "name": "n", "state": "ready"}),
        Some(&"send") => json!({"status": "delivered"}),
        other => panic!("{other:?} called"),
    };
    let steps = joined::Steps {
        words: &["new", "--machine", "gcp-agent-lane-3", "-n", "n", "-d", "--json"],
        target: "gcp-agent-lane-3/n",
        prompt: Some("go"),
        receipt: false,
    };
    let (started, sent) = joined::start_chat(
        &steps,
        Duration::from_secs(5),
        Duration::from_millis(10),
        slow_acp(Duration::ZERO, answers, &calls),
    )
    .unwrap();
    let said: Vec<String> = calls.into_inner().into_iter().map(|(words, _)| words).collect();
    assert_eq!(said.len(), 2, "{said:?}");
    assert!(said[1].starts_with("send gcp-agent-lane-3/n - --no-wait"), "{said:?}");
    // The answer keeps the record's id and name, not its whole 27 KB.
    let answer = joined::start_answer(&machine, "gcp-agent-lane-3/n", started, sent);
    assert_eq!(answer["placement"], "peer:gcp-agent-lane-3");
    assert_eq!(answer["remote_session_id"], "s-1");
    assert_eq!(answer["start"], json!({"sessionId": "s-1", "name": "n"}));
    assert_eq!(answer["next"]["wait"], "cmux chat wait gcp-agent-lane-3/n");
}

/// A fake `cmux acp` for a wait: `acp wait` answers `waits` in turn, `session info` `infos`.
fn wait_acp<'a>(
    waits: &'a std::cell::RefCell<Vec<Result<Value, Value>>>,
    infos: &'a std::cell::RefCell<Vec<Value>>,
    said: &'a std::cell::RefCell<Vec<String>>,
) -> impl FnMut(&[&str], Option<&str>, Duration) -> Result<Value, Value> + 'a {
    move |words, _stdin, _limit| {
        said.borrow_mut().push(words.join(" "));
        match words.first() {
            Some(&"wait") => waits.borrow_mut().remove(0),
            Some(&"session") => Ok(infos.borrow_mut().remove(0)),
            other => panic!("{other:?} called"),
        }
    }
}

fn waited(status: &str, reply: &str) -> Value {
    json!({"sessions": [{"name": "h/n", "status": status, "reply": reply, "error": null,
                         "pendingPermissions": 0}], "timedOut": false})
}

/// hq#11835 row 6: `cmux chat --on MACHINE --wait` was refused ("--wait and --timeout wait for
/// a chat here or in Cloud"). It waits through `acpmux wait` now, and a wait that came back
/// before the prompt's turn began (the chat still idle from the turn before) waits again.
#[test]
fn a_wait_on_another_machine_is_for_the_prompts_turn() {
    let said = std::cell::RefCell::new(Vec::new());
    // The first wait sees the turn before (the count is still 1); the second, the new turn.
    let waits = std::cell::RefCell::new(vec![
        Ok(waited("ready", "the old reply")),
        Ok(waited("ready", "ok")),
    ]);
    let infos = std::cell::RefCell::new(vec![
        json!({"turnCount": 1, "status": "ready"}),
        json!({"turnCount": 2, "status": "ready"}),
    ]);
    let outcome =
        joined::wait_turn("h/n", Some(1), Duration::from_secs(30), wait_acp(&waits, &infos, &said));
    let Outcome::Done(answer) = outcome else { panic!("{outcome:?}") };
    assert_eq!(answer["reply"], "ok");
    assert_eq!(answer["session_id"], "h/n");
    assert_eq!(answer["follow_up"]["wait"], "cmux chat wait h/n");
    let said = said.into_inner();
    assert_eq!(said.iter().filter(|words| words.starts_with("wait h/n --timeout ")).count(), 2);
    // `chat wait` (no baseline) takes the first answer and reads no info.
    let said = std::cell::RefCell::new(Vec::new());
    let waits = std::cell::RefCell::new(vec![Ok(waited("ready", "last reply"))]);
    let infos = std::cell::RefCell::new(Vec::new());
    let outcome =
        joined::wait_turn("h/n", None, Duration::from_secs(30), wait_acp(&waits, &infos, &said));
    assert!(matches!(&outcome, Outcome::Done(answer) if answer["reply"] == "last reply"));
    assert_eq!(said.into_inner().len(), 1);
    // An info acpmux cannot answer leaves the wait's word: never a wait with no end.
    let said = std::cell::RefCell::new(Vec::new());
    let waits = std::cell::RefCell::new(vec![Ok(waited("ready", "ok"))]);
    let infos = std::cell::RefCell::new(vec![json!({"error": {"code": "no_session"}})]);
    let outcome =
        joined::wait_turn("h/n", Some(0), Duration::from_secs(30), wait_acp(&waits, &infos, &said));
    assert!(matches!(&outcome, Outcome::Done(answer) if answer["reply"] == "ok"));
}

/// acpmux's wait exits 3 at its timeout and 2 on a permission, its answer on stdout: they are
/// `chat.wait_timeout` (exit 3) and `chat.permission_waiting` (exit 2), as for a chat here.
#[test]
fn a_wait_on_another_machine_times_out_and_stops_at_a_permission_as_here() {
    let failed =
        |answer: Value| Err(json!({"code": "acpmux.failed", "details": {"answer": answer}}));
    let run = |first: Result<Value, Value>| {
        let said = std::cell::RefCell::new(Vec::new());
        let waits = std::cell::RefCell::new(vec![first]);
        let infos = std::cell::RefCell::new(Vec::new());
        joined::wait_turn("h/n", None, Duration::from_secs(30), wait_acp(&waits, &infos, &said))
    };
    let Outcome::Failed { error, exit } = run(failed(json!({"sessions": [], "timedOut": true})))
    else {
        panic!("done")
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.wait_timeout"), 3), "{error}");
    assert_eq!(error["details"]["answer"]["timed_out"], true);
    let mut blocked = waited("permission", "");
    blocked["sessions"][0]["pendingPermissions"] = json!(1);
    let Outcome::Failed { error, exit } = run(failed(blocked)) else { panic!("done") };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.permission_waiting"), 2), "{error}");
    // A failure with no answer is the chat lost (exit 1), not a hang.
    let Outcome::Failed { error, exit } = run(Err(json!({"code": "acpmux.unreachable"}))) else {
        panic!("done")
    };
    assert_eq!((error["code"].as_str(), exit), (Some("chat.lost"), 1), "{error}");
    // The start's ids stay in the answer `--wait` prints.
    let done = joined::with_answer(
        Outcome::Done(json!({"reply": "ok"})),
        json!({"session_id": "h/n", "placement": "peer:h", "reply": "not this"}),
    );
    let Outcome::Done(answer) = done else { unreachable!() };
    assert_eq!(
        (answer["reply"].as_str(), answer["placement"].as_str()),
        (Some("ok"), Some("peer:h"))
    );
}

/// `acp wait` prints its answer pretty and exits 2 or 3: the whole answer is kept with the
/// failure (it was lost: only a single JSON line was parsed on a failing exit).
#[test]
fn a_failing_cmux_acp_keeps_its_pretty_answer() {
    let mut shell = cmux_process::Command::new("/bin/sh");
    shell.args(["-c", "printf '{\\n  \"timedOut\": true,\\n  \"sessions\": []\\n}\\n'; exit 3"]);
    let error =
        joined::run_acp(shell, &["wait", "h/n"], None, Duration::from_secs(60)).unwrap_err();
    assert_eq!(error["code"], "acpmux.failed", "{error}");
    assert_eq!(error["details"]["answer"]["timedOut"], true, "{error}");
}

/// A refusal acpmux says may be asked again stays retryable (chat-move readback pass 5, run
/// 46331554035: `auto.unreachable` with `retryable: true` read back as `retryable: false`); one
/// that says nothing is not.
#[test]
fn a_failing_cmux_acp_keeps_whether_it_may_be_asked_again() {
    let run = |script: &str| {
        let mut shell = cmux_process::Command::new("/bin/sh");
        shell.args(["-c", script]);
        joined::run_acp(shell, &["session", "place"], None, Duration::from_secs(60)).unwrap_err()
    };
    let again = run(
        r#"printf '%s' '{"error":{"code":"runtime","data":{"reason":"auto.unreachable","retryable":true},"retryable":true}}' >&2; exit 1"#,
    );
    assert_eq!(
        (again["code"].as_str(), &again["retryable"]),
        (Some("acpmux.failed"), &json!(true)),
        "{again}"
    );
    let final_ = run(
        r#"printf '%s' '{"error":{"code":"runtime","data":{"reason":"auto.off","retryable":false}}}' >&2; exit 1"#,
    );
    assert_eq!(final_["retryable"], json!(false), "{final_}");
    let plain = run("echo boom >&2; exit 1");
    assert_eq!(plain["retryable"], json!(false), "{plain}");
}

/// Door A timing run (huge-blue/doora-timing, 2026-11-16): `cmux device add` printed
/// `cmux chat --on doora-vm-1 --prompt '…'`, and on a Mac with no cmux session running that
/// line failed in 0 s with "cannot connect to cmux session": the catalog read had no app to
/// ask, and that refusal was final. With no session, the joined machine is still found through
/// acpmux and the account, which need no app.
#[test]
fn the_line_device_add_prints_finds_the_machine_with_no_cmux_session() {
    let no_session = || {
        Err(json!({"code": "daemon.unreachable", "message": "cannot connect to cmux session",
                   "details": {}, "retryable": true}))
    };
    let on = |on: &'static str| {
        route_or_joined(
            Some(on),
            || {
                route(
                    Some(on),
                    Reads {
                        catalog: no_session,
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: unread_peers,
                    },
                )
            },
            Sources {
                hub: || vec![json!({"name": "doora-vm-1", "connected": true, "via": "hub"})],
                rows: || {
                    Ok(vec![json!({"kind": "joined", "id": "m_vm1", "name": "doora-vm-1",
                                   "hostname": "doora-vm-1", "state": "online"})])
                },
            },
        )
    };
    assert_eq!(on("doora-vm-1"), joined_at(Some("m_vm1"), "doora-vm-1", "doora-vm-1"));
    // A name no joined machine has keeps the session's own refusal.
    assert_eq!(on("nowhere").unwrap_err()["code"], "daemon.unreachable");
}

/// Door A timing run: two Ubuntu VMs added as doora-vm-1 and doora-vm-2 both have the host
/// name `ubuntu`. A current acpmux heartbeats with the name it joined with, so the hub lists
/// `doora-vm-1`: the chat goes to that host, never to the shared host name.
#[test]
fn a_joined_machine_is_reached_by_the_name_it_joined_with_not_its_host_name() {
    let rows = || {
        Ok(vec![
            json!({"kind": "joined", "id": "m_vm1", "name": "doora-vm-1", "hostname": "ubuntu",
                   "state": "online"}),
            json!({"kind": "joined", "id": "m_vm2", "name": "doora-vm-2", "hostname": "ubuntu",
                   "state": "online"}),
        ])
    };
    let hub = || {
        vec![
            json!({"name": "doora-vm-1", "connected": true, "via": "hub"}),
            json!({"name": "doora-vm-2", "connected": true, "via": "hub"}),
        ]
    };
    for (name, id) in [("doora-vm-1", "m_vm1"), ("doora-vm-2", "m_vm2")] {
        let found = route_or_joined(
            Some(name),
            || {
                route(
                    Some(name),
                    Reads {
                        catalog: || Ok(catalog()),
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: || Ok(peers()),
                    },
                )
            },
            Sources { hub, rows },
        );
        assert_eq!(found, joined_at(Some(id), name, name));
    }
}

/// own-machine-parity run 45367945285: two tagged builds signed in on one Mac (A and B, one host
/// name), and the hub listing neither yet. A's Machines list shows B joined and connected; the
/// account rows come from that list ([`joined::rows_from_app_list`]), so `--on B` (by its name or
/// its `joined:ID`) starts on B by the name it joined with, never on the host name A shares.
#[test]
fn a_machine_the_apps_list_shows_joined_is_a_chat_target_by_the_name_it_joined_with() {
    let row_of = |id: &str, name: &str, state: &str| {
        json!({"id": format!("joined:{id}"), "kind": "joined", "name": name, "online": true,
               "linkState": "connected",
               "joined": {"id": id, "name": name, "hostname": "mac-1795", "state": state,
                          "platform": "macos"}})
    };
    let app_list = json!({"machines": [
        {"id": "local", "kind": "local", "name": "This Mac", "joined": null},
        {"id": "vm_1", "kind": "cloud", "name": "cmux-vm", "joined": null},
        row_of("m_a", "mac-1795-iospair-90001", "online"),
        row_of("m_b", "mac-1795-iospair-90002", "online"),
        row_of("m_old", "mac-0001-iospair-90002", "offline"),
    ]});
    let rows = joined::rows_from_app_list(&app_list);
    assert_eq!(rows.len(), 3, "only the joined rows, as account rows: {rows:?}");
    assert!(rows.iter().all(|row| row["kind"] == "joined"));
    let on = |on: &str| {
        route_or_joined(
            Some(on),
            || {
                route(
                    Some(on),
                    Reads {
                        catalog: || Ok(catalog()),
                        signed_in: || Ok(true),
                        cloud_machines: || Ok(listed()),
                        peers: no_peers,
                    },
                )
            },
            Sources { hub: Vec::new, rows: || Ok(joined::rows_from_app_list(&app_list)) },
        )
    };
    let b = joined_at(Some("m_b"), "mac-1795-iospair-90002", "mac-1795-iospair-90002");
    assert_eq!(on("mac-1795-iospair-90002"), b);
    assert_eq!(on("joined:m_b"), b);
    // A host name only one live machine has is still what an older acpmux heartbeats with.
    let single = || {
        Ok(vec![json!({"kind": "joined", "id": "m_desk", "name": "Desk Mac",
                       "hostname": "mini-2", "state": "online"})])
    };
    let desk = route_or_joined(
        Some("Desk Mac"),
        || Err(json!({"code": "chat_target.unknown_device"})),
        Sources { hub: Vec::new, rows: single },
    );
    assert_eq!(desk, joined_at(Some("m_desk"), "Desk Mac", "mini-2"));
}

/// cmux#46701: `cmux chat --on cloud` takes what the composer's Cloud start picks: harness,
/// model, effort, mode, and a folder (`--cwd`, `--from-folder`) or No folder (`--no-folder`).
/// Each reaches `cloud start-chat`, which checks them again.
#[test]
fn a_cloud_chat_takes_the_composers_effort_mode_and_no_folder() {
    let cloud = start(&[
        "--on",
        "cloud",
        "--harness",
        "codex",
        "--model",
        "gpt-x",
        "--effort",
        "high",
        "--mode",
        "plan",
        "--no-folder",
        "-p",
        "1+1?",
    ]);
    assert!(cloud.no_folder);
    let words_out = cloud_words(&cloud, &Machine::New).unwrap();
    assert_eq!(
        words_out,
        words(&[
            "--prompt",
            "1+1?",
            "--agent",
            "codex",
            "--model",
            "gpt-x",
            "--effort",
            "high",
            "--mode",
            "plan",
            "--no-folder",
        ])
    );
    let super::super::cloud_start_chat::Parsed::Run(request) =
        super::super::cloud_start_chat::parse(&words_out, || Ok(String::new())).unwrap()
    else {
        panic!("help")
    };
    assert_eq!((request.effort.as_deref(), request.mode.as_deref()), (Some("high"), Some("plan")));
    assert!(TAKES_VALUE.contains(&"--effort") && TAKES_VALUE.contains(&"--mode"));
    assert!(USAGE.get().contains("--effort EFFORT") && USAGE.get().contains("--no-folder"));
}

#[test]
fn no_folder_is_refused_with_a_folder_and_bad_settings_are_refused() {
    for folder in [&["--cwd", "/w"][..], &["--from-folder", "."], &["--repo", "o/n"]] {
        let mut list = vec!["--on", "cloud", "--no-folder", "-p", "go"];
        list.extend_from_slice(folder);
        assert!(parse(&words(&list), None).is_err(), "{list:?}");
    }
    assert!(parse(&words(&["--effort", "a b", "go"]), None).is_err());
    assert!(parse(&words(&["--mode", "-x", "go"]), None).is_err());
}

/// The effort and mode of a chat here go to `agents chat new` (they used to be refused).
#[test]
fn a_chat_here_takes_effort_and_mode_too() {
    let here = start(&["--effort", "low", "--mode", "plan", "hi"]);
    assert_eq!(
        here_words(&[], &here).unwrap(),
        words(&["agents", "chat", "new", "--effort", "low", "--mode", "plan", "--", "hi"])
    );
    here_preflight(&here).unwrap();
}

/// A joined machine's start takes no effort or mode: refused, never dropped.
#[test]
fn a_joined_machine_refuses_effort_and_mode() {
    let machine = JoinedMachine {
        id: None,
        name: "studio".into(),
        host: "studio".into(),
        carrier: Carrier::Hub,
    };
    let error = joined::start_words(&start(&["--effort", "low", "go"]), &machine, "n").unwrap_err();
    assert!(error.0.contains("--effort and --mode"), "{}", error.0);
}

/// What `lane start` passes `cloud start-chat` (product_cloud_lanes.py), by `cmux chat`'s names:
/// a VM made or reused by name, no focus taken, the account and making room.
#[test]
fn a_lane_start_is_one_cmux_chat() {
    assert_eq!(at("vm:new:lane-x", true).unwrap(), Route::Cloud(Machine::Named("lane-x".into())));
    assert_eq!(code(at("vm:new: ", true)), "chat_target.unknown_vm");
    let lane = start(&[
        "--on",
        "vm:new:lane-x",
        "--no-focus",
        "--make-room",
        "--account",
        "team:t1",
        "-p",
        "go",
    ]);
    assert_eq!(
        cloud_words(&lane, &Machine::Named("lane-x".into())).unwrap(),
        words(&[
            "--prompt",
            "go",
            "--name",
            "lane-x",
            "--account",
            "team:t1",
            "--no-focus",
            "--make-room"
        ])
    );
    assert!(parse(&words(&["--account", " ", "go"]), None).is_err());
}

/// `cmux chat ls` (and `acpmux chat ls`, forwarded) started a chat whose prompt was "ls"
/// (ask-cbd4994acf): a lone CLI verb is refused with its command; a sentence or `new WORD` starts.
#[test]
fn a_lone_cli_verb_is_no_prompt() {
    for verb in ["ls", "show", "stop", "info", "last", "status", "history"] {
        let error = verb_not_prompt(&words(&[verb])).expect(verb);
        assert!(error.0.contains("no chat was started"), "{verb}: {}", error.0);
    }
    assert!(verb_not_prompt(&words(&["ls"])).unwrap().0.contains("cmux chats ls"));
    assert!(verb_not_prompt(&words(&["fix the tests"])).is_none());
    assert!(verb_not_prompt(&words(&["ls", "the", "files"])).is_none());
    assert!(verb_not_prompt(&words(&["hello"])).is_none());
    assert!(verb_not_prompt(&[]).is_none());
}

/// `cmux chat ls --json` runs `cmux chats ls --json`; `chat lsx`, `chats ls` and a prompt stay.
#[test]
fn acpmux_list_spellings_run_in_cmux() {
    let mut args = words(&["chat", "ls", "--json"]);
    assert!(list_spellings(&mut args));
    assert_eq!(args, words(&["chats", "ls", "--json"]));
    let mut args = words(&["--json", "chat", "ls"]);
    assert!(list_spellings(&mut args));
    assert_eq!(args, words(&["--json", "chats", "ls"]));
    for (typed, runs) in [
        (&["agents", "ls"][..], &["agent", "ls"][..]),
        (&["agents", "list", "lane"], &["agent", "ls", "lane"]),
    ] {
        let mut args = words(typed);
        assert!(list_spellings(&mut args), "{typed:?}");
        assert_eq!(args, words(runs));
    }
    for kept in [
        &["chat", "lsx"][..],
        &["chats", "ls"],
        &["chat", "ls the files"],
        &["chat"],
        &["session", "ls"],
        &["agents", "snapshot"],
        &["sessions", "lane"],
        &["sessions", "ls"],
        &["sessions"],
        &["--json", "sessions", "--all"],
    ] {
        let mut args = words(kept);
        assert!(!list_spellings(&mut args), "{kept:?}");
        assert_eq!(args, words(kept));
    }
}
