use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};

use serde_json::{Value, json};

use super::*;

fn words(words: &[&str]) -> Vec<String> {
    words.iter().map(|word| (*word).to_owned()).collect()
}

fn parsed(command_words: &[&str]) -> Result<Command, &'static str> {
    parse(&words(command_words))
}

fn identify_answer(bundle_id: &str) -> Value {
    json!({ "id": 1, "ok": true, "result": { "app": "cmux-next", "bundle_id": bundle_id } })
}

/// A fake app control socket: answers each request line with the next response, stops when they
/// run out, and returns every request it read.
fn fake_app(responses: Vec<Value>) -> (UnixStream, std::thread::JoinHandle<Vec<Value>>) {
    let dir = cmux_unix_socket::short_test_dir("cmux-variants");
    let socket = dir.path().join("app.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let client = UnixStream::connect(&socket).unwrap();
    let app = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut writer = stream;
        let (mut received, mut line) = (Vec::new(), String::new());
        for response in responses {
            line.clear();
            if reader.read_line(&mut line).unwrap() == 0 {
                break;
            }
            received.push(serde_json::from_str::<Value>(&line).unwrap());
            writeln!(writer, "{response}").unwrap();
        }
        // A request past the last answer is recorded too: it is a write the test did not expect.
        line.clear();
        if reader.read_line(&mut line).unwrap_or(0) > 0 {
            received.push(serde_json::from_str::<Value>(&line).unwrap_or(json!(line)));
        }
        drop(dir);
        received
    });
    (client, app)
}

fn quiet() -> GlobalArgs {
    GlobalArgs { output: OutputMode::Quiet, ..GlobalArgs::default() }
}

fn ok(result: Value) -> Value {
    json!({ "id": 1, "ok": true, "result": result })
}

/// The app's `debug.tunables` row of switch `motion.splitInset` (Swift `DebugSettingsModel.tunableRow`).
fn split_inset(value: &str) -> Value {
    json!({
        "key": "variants.motion.splitInset", "section": "variants", "label": "motion.splitInset",
        "value": value, "default": "a", "changed": value != "a", "read_cadence": "live", "applies": true,
        "help": "The gap around a new split pane.",
        "options": [{ "value": "a", "title": "6 pt inset" }, { "value": "b", "title": "Flush" }],
    })
}

fn listed(rows: &[Value]) -> Value {
    ok(json!({ "count": rows.len(), "tunables": rows }))
}

/// Runs `cmux debug variants <command_words>` against a fake DEV app that answers `answers` after
/// its `system.identify`; returns the exit code and every request the app received.
fn run_against(command_words: &[&str], answers: Vec<Value>) -> (i32, Vec<Value>) {
    let mut responses = vec![identify_answer("com.cmuxterm.app.debug.variants")];
    responses.extend(answers);
    let (mut stream, app) = fake_app(responses);
    let code = run(&quiet(), &mut stream, parsed(command_words).unwrap());
    drop(stream);
    (code, app.join().unwrap())
}

fn tunables_params(requests: &[Value]) -> Vec<Value> {
    requests
        .iter()
        .filter(|request| request["method"] == "debug.tunables")
        .map(|request| {
            let mut params = request["params"].clone();
            params.as_object_mut().unwrap().remove("origin");
            params
        })
        .collect()
}

/// The verbs, with or without the `variants.` key prefix on a name; anything else is the usage.
#[test]
fn the_verbs_parse() {
    assert_eq!(parsed(&[]), Ok(Command::List));
    assert_eq!(parsed(&["list"]), Ok(Command::List));
    let set = Command::Set { name: "motion.splitInset".into(), variant: "b".into() };
    assert_eq!(parsed(&["set", "motion.splitInset", "b"]), Ok(set));
    let prefixed = Command::Set { name: "motion.splitInset".into(), variant: "b".into() };
    assert_eq!(parsed(&["set", "variants.motion.splitInset", "b"]), Ok(prefixed));
    assert_eq!(
        parsed(&["reset", "motion.splitInset"]),
        Ok(Command::Reset { name: "motion.splitInset".into() })
    );
    assert_eq!(parsed(&["reset", "--all"]), Ok(Command::ResetAll));
    assert_eq!(parsed(&["open"]), Ok(Command::Open));
    assert_eq!(parsed(&["--help"]), Ok(Command::Help));
    assert_eq!(parsed(&["set", "x", "b", "--help"]), Ok(Command::Help));
    for bad in [
        &["set", "motion.splitInset"][..],
        &["reset"],
        &["reset", "--bogus"],
        &["frob"],
        &["set", "variants.", "b"],
    ] {
        assert!(parsed(bad).unwrap_err().contains("Usage: cmux debug variants"), "{bad:?}");
    }
}

/// `list` reads the Variants section of the app's tunable store, after identifying a debug build.
#[test]
fn list_reads_the_variants_section() {
    let (code, requests) = run_against(&[], vec![listed(&[split_inset("b")])]);
    assert_eq!(code, 0);
    assert_eq!(requests[0]["method"], "system.identify");
    assert_eq!(
        tunables_params(&requests),
        vec![json!({ "action": "list", "section": "variants" })]
    );
}

/// `set` writes the variant to `variants.<name>` once the switch has it.
#[test]
fn set_writes_a_variant_the_switch_has() {
    let (code, requests) = run_against(
        &["set", "motion.splitInset", "b"],
        vec![listed(&[split_inset("a")]), ok(split_inset("b"))],
    );
    assert_eq!(code, 0);
    assert_eq!(
        tunables_params(&requests),
        vec![
            json!({ "action": "list", "section": "variants" }),
            json!({ "action": "set", "key": "variants.motion.splitInset", "value": "b" }),
        ]
    );
}

/// A variant the switch does not have, or a switch that does not exist, writes nothing (exit 1).
#[test]
fn an_unknown_variant_or_switch_writes_nothing() {
    for command in [
        &["set", "motion.splitInset", "c"][..],
        &["set", "motion.other", "b"],
        &["reset", "motion.other"],
    ] {
        let (code, requests) = run_against(command, vec![listed(&[split_inset("a")])]);
        assert_eq!(code, 1, "{command:?}");
        assert_eq!(
            tunables_params(&requests),
            vec![json!({ "action": "list", "section": "variants" })],
            "{command:?} wrote: {requests:?}"
        );
    }
}

/// `reset NAME` resets that key and reads its row again; `reset --all` resets the section.
#[test]
fn reset_takes_one_switch_or_the_section() {
    let (code, requests) = run_against(
        &["reset", "variants.motion.splitInset"],
        vec![listed(&[split_inset("b")]), ok(json!({ "available": true })), ok(split_inset("a"))],
    );
    assert_eq!(code, 0);
    assert_eq!(
        tunables_params(&requests)[1..],
        [
            json!({ "action": "reset", "key": "variants.motion.splitInset" }),
            json!({ "action": "get", "key": "variants.motion.splitInset" }),
        ]
    );
    let (code, requests) = run_against(
        &["reset", "--all"],
        vec![ok(json!({ "available": true })), listed(&[split_inset("a")])],
    );
    assert_eq!(code, 0);
    assert_eq!(tunables_params(&requests)[0], json!({ "action": "reset", "section": "variants" }));
}

/// A release, nightly or rc app is refused before anything but `system.identify` is sent.
#[test]
fn an_app_that_is_not_a_debug_build_is_refused() {
    for bundle in ["com.cmuxterm.app", "com.cmuxterm.app.nightly"] {
        let (mut stream, app) = fake_app(vec![identify_answer(bundle), listed(&[])]);
        assert_eq!(run(&quiet(), &mut stream, Command::List), 1, "{bundle}");
        drop(stream);
        assert_eq!(app.join().unwrap().len(), 1, "{bundle}: sent more than identify");
    }
}

/// The human text: the variant in force marked, the default, the help, and a relaunch note for a
/// launch-time switch whose stored variant this launch is not running.
#[test]
fn the_human_text_marks_the_variant_in_force() {
    let text = row_text(&split_inset("b"));
    assert_eq!(
        text,
        "motion.splitInset = b (default a)\n  The gap around a new split pane.\n    a            6 pt inset\n  * b            Flush"
    );
    let mut launch = split_inset("b");
    launch["read_cadence"] = json!("launch");
    launch["applies"] = json!(false);
    launch["applies_why"] = json!("read once while the app starts");
    assert!(row_text(&launch).ends_with("\n  needs a relaunch: read once while the app starts"));
    assert!(list_text(&[]).starts_with("No variant switches in this build."));
}
