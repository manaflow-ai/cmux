use super::super::cloud_start_chat::Ran;
use super::*;
use std::time::{Duration, Instant};

struct Fake {
    answer: (i32, String, String),
    asked: Vec<Vec<String>>,
}

impl Runner for Fake {
    fn cmux(&mut self, args: &[String]) -> Ran {
        self.asked.push(args.to_vec());
        Ran { code: self.answer.0, stdout: self.answer.1.clone(), stderr: self.answer.2.clone() }
    }
    fn pause(&mut self, _: Duration) {}
    fn now(&mut self) -> Instant {
        Instant::now()
    }
    fn fresh_name(&mut self) -> String {
        String::new()
    }
}

fn fake(stdout: &str) -> Fake {
    let reply = json!({"result": {"stdout": stdout, "exit_code": 0}});
    Fake { answer: (0, reply.to_string(), String::new()), asked: Vec::new() }
}

fn words(w: &[&str]) -> Vec<String> {
    w.iter().map(|s| (*s).to_owned()).collect()
}

fn vm(provider: &'static str) -> Ask {
    Ask { machine: "vm_1".into(), provider }
}

#[test]
fn it_parses_the_machine_and_provider() {
    let mut out = OutputMode::Human;
    assert_eq!(parse(&words(&["--machine", "vm_1"]), &mut out), Ok(Some(vm("all"))));
    assert_eq!(
        parse(&words(&["--target=machine:vm_1", "--provider", "codex", "--json"]), &mut out),
        Ok(Some(vm("codex")))
    );
    assert_eq!(out, OutputMode::Json);
    assert_eq!(
        parse(&words(&["--machine", "vm_1", "--provider=gemini"]), &mut out),
        Ok(Some(vm("gemini")))
    );
    assert_eq!(parse(&words(&["--help"]), &mut out), Ok(None));
    assert!(parse(&words(&[]), &mut out).is_err());
    assert!(parse(&words(&["--machine", "vm;rm"]), &mut out).is_err());
    assert!(parse(&words(&["--machine", "vm_1", "--provider", "x;rm"]), &mut out).is_err());
}

#[test]
fn vm_and_machine_logout_are_the_verb() {
    let (_, rest) = verb_args(&words(&["--json", "vm", "logout", "--machine", "vm_1"])).unwrap();
    assert_eq!(rest, ["--machine", "vm_1"]);
    let (_, rest) = verb_args(&words(&["--machine", "vm_2", "machine", "logout"])).unwrap();
    assert_eq!(rest, ["--machine", "vm_2"]);
    assert!(verb_args(&words(&["vm", "ls"])).is_none());
    assert!(verb_args(&words(&["cloud", "logout"])).is_none());
}

#[test]
fn the_guest_runs_the_machine_logout_as_the_work_user() {
    let g = guest("codex");
    assert!(g.contains("acp --json machine-logout --provider codex"), "{g}");
    assert!(g.contains("setpriv --reuid=cmux"), "{g}");
    let mut runner = fake("");
    let _ = ask(&mut runner, &vm("claude"), &Route::App);
    let asked = &runner.asked[0];
    assert_eq!(asked[..4], ["cloud", "exec", "--target", "machine:vm_1"]);
    assert!(asked.iter().any(|a| a.ends_with("--provider claude 2>/dev/null; true")));
    let mut runner = fake("");
    let _ = ask(&mut runner, &vm("all"), &Route::Direct { team: Some("t".into()) });
    let asked = &runner.asked[0];
    assert_eq!(asked[..4], ["--json", "machine", "access", "exec"]);
    assert!(asked.windows(2).any(|w| w == ["--team", "t"]));
}

#[test]
fn it_returns_the_report_with_its_id_and_lines() {
    let report = json!({"ok": true, "daemon": true, "providers": [
        {"provider": "claude", "signedIn": false, "cliLogout": "ok", "removed": ["/home/cmux/.claude/.credentials.json"]},
        {"provider": "gemini", "signedIn": false, "cliLogout": "none", "removed": []},
    ]});
    let mut runner = fake(&format!("noise\n{report}\n"));
    let got = ask(&mut runner, &vm("all"), &Route::App).unwrap();
    assert_eq!(got["machine_id"], "vm_1");
    assert_eq!(
        lines(&got),
        [
            "claude: signed out (1 login file(s) removed)",
            "gemini: signed out (0 login file(s) removed)",
            "ok: no provider login stays on the machine",
        ]
    );
    let bad = json!({"ok": false, "providers": [
        {"provider": "codex", "signedIn": null, "reason": "still_signed_in", "error": "codex is still signed in here: /home/cmux/.codex/auth.json"},
    ]});
    assert_eq!(
        lines(&bad),
        [
            "codex: NOT signed out: codex is still signed in here: /home/cmux/.codex/auth.json",
            "not ok"
        ]
    );
}

#[test]
fn an_old_or_odd_machine_is_a_typed_error() {
    let err = ask(&mut fake(""), &vm("all"), &Route::App).unwrap_err();
    assert_eq!(err["code"], "machine_logout.unsupported");
    let err = ask(&mut fake("{\"agents\":{}}\n"), &vm("all"), &Route::App).unwrap_err();
    assert_eq!(err["code"], "machine_logout.invalid_reply");
    assert_eq!(off()["code"], "auto_cloud.off");
}
