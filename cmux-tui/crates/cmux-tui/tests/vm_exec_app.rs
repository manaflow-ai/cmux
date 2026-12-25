//! `cmux vm exec NAME -- CMD` as a person runs it, against the test app of `vm_ls_app`.
#![cfg(unix)]

use serde_json::{Value, json};

use crate::vm_ls_app::{App, row};

fn app(says: Value) -> App {
    App::saying(
        vec![row("vm-a1", "dev", "running", None), row("vm-b2", "api", "paused", Some("Acme"))],
        says,
    )
}

#[test]
fn a_commands_output_and_exit_code_come_through_as_they_are() {
    let (out, err) =
        ("\u{1b}[32mok\u{1b}[0m\ttwo  spaces\r\nno newline", "warn: \u{1b}[1mbad\u{1b}[0m\n");
    for code in [0, 7, 127, 255] {
        let app = app(json!({"cloud exec": {"exit_code": code, "stdout": out, "stderr": err}}));
        let ran = app.output(&["exec", "dev", "--", "make", "test"]);
        assert_eq!(ran.status.code(), Some(code));
        assert_eq!(String::from_utf8(ran.stdout).unwrap(), out);
        // A running VM: no word of ours among the command's.
        assert_eq!(String::from_utf8(ran.stderr).unwrap(), err);
        assert_eq!(app.ran(), ["cloud exec vm-a1"]);
    }
}

#[test]
fn a_paused_vm_is_started_first_and_says_so_beside_the_output() {
    let app = app(json!({"cloud exec": {"exit_code": 0, "stdout": "hi\n", "stderr": ""}}));
    for words in
        [&["exec", "api", "--", "ls"][..], &["exec", "--target", "machine:vm-b2", "--", "ls"]]
    {
        let ran = app.output(words);
        assert_eq!(ran.status.code(), Some(0));
        assert_eq!(String::from_utf8(ran.stderr).unwrap(), "cmux: api is paused; starting it\n");
        assert!(String::from_utf8(ran.stdout).unwrap().contains("hi"));
        assert_eq!(app.ran(), ["cloud resume-machine vm-b2", "cloud exec vm-b2"]);
    }
    // `--json` keeps stdout one answer.
    let ran = app.output(&["exec", "--json", "api", "--", "ls"]);
    let answer: Value = serde_json::from_slice(&ran.stdout).unwrap();
    assert!(answer.to_string().contains("\"exit_code\":0"), "{answer}");
    assert!(String::from_utf8(ran.stderr).unwrap().contains("api is paused; starting it"));
}

#[test]
fn a_paused_vm_that_does_not_start_runs_nothing() {
    let app = app(json!({"cloud resume-machine": {"error": {
        "code": "cloud.quota.minutes", "message": "This month's machine time is used up.", "data": {}}}}));
    let (code, text) = app.vm(&["exec", "api", "--", "ls"]);
    assert_eq!(code, 1, "{text}");
    assert!(text.contains("machine time is used up"), "{text}");
    assert_eq!(app.ran(), ["cloud resume-machine vm-b2"]);
}
