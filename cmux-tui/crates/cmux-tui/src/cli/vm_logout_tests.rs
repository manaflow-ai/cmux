use std::time::Duration;

use cmux_cloud_start_core::machine_bootstrap::ExecAnswer;
use serde_json::json;

use super::*;

fn words(list: &[&str]) -> Vec<String> {
    list.iter().map(|w| (*w).to_owned()).collect()
}

/// A VM whose `acpmux` answers `reply` to every command, and that records each.
struct FakeVm {
    reply: Result<String, String>,
    ran: Vec<String>,
}

impl Guest for FakeVm {
    fn write(&mut self, _: &str, _: &[u8], _: u32) -> Result<(), String> {
        Err("not used".into())
    }

    fn exec(&mut self, command: &str) -> Result<ExecAnswer, String> {
        self.ran.push(command.to_owned());
        let stdout = self.reply.clone()?;
        Ok(ExecAnswer { exit_code: 0, stdout, stderr: String::new() })
    }

    fn pause(&mut self, _: Duration) {}
}

#[test]
fn a_bare_logout_asks_for_every_agent_and_agent_names_only_those() {
    assert_eq!(parse(&words(&["vm_a"])).unwrap(), Args { vm_id: "vm_a".into(), agents: vec![] });
    let one = parse(&words(&["--agent", "codex", "vm_a", "--agent=codex"])).unwrap();
    assert_eq!(one.agents, ["codex"]);
    assert!(parse(&words(&["vm_a", "--agent", "grok"])).unwrap_err().contains("grok"));
    assert!(parse(&words(&[])).is_err(), "a VM is required");
    assert!(parse(&words(&["vm_a", "vm_b"])).is_err());
    assert!(parse(&words(&["vm_a", "--force"])).is_err());
    assert_eq!(commands(&[]), ["acpmux --json machine-logout --provider all"]);
    assert_eq!(
        commands(&["claude", "gemini"]),
        [
            "acpmux --json machine-logout --provider claude",
            "acpmux --json machine-logout --provider gemini"
        ]
    );
}

#[test]
fn the_vms_read_back_is_the_answer() {
    let report = json!({"ok": false, "providers": [
        {"provider": "claude", "signedIn": false, "removed": []},
        {"provider": "codex", "signedIn": null, "error": "codex is still signed in here"},
    ]});
    let mut vm = FakeVm { reply: Ok(format!("a notice\n{report}\n")), ran: vec![] };
    let rows = sign_out(&mut vm, &[]);
    assert_eq!(vm.ran.len(), 1);
    let (value, ok) = answer("vm_a", &rows);
    assert!(!ok, "{value}");
    assert_eq!(
        lines("vm_a", &rows),
        [
            "claude: signed out of vm_a",
            "codex: NOT signed out of vm_a: codex is still signed in here"
        ]
    );
}

#[test]
fn every_agent_signed_out_is_ok() {
    let report = json!({"ok": true, "providers": [{"provider": "gemini", "signedIn": false}]});
    let mut vm = FakeVm { reply: Ok(report.to_string()), ran: vec![] };
    let rows = sign_out(&mut vm, &["gemini"]);
    assert!(answer("vm_a", &rows).1);
}

#[test]
fn no_report_is_never_signed_out() {
    // An unreachable VM, and a VM whose acpmux has no machine-logout yet.
    for reply in [Err("exec refused".to_owned()), Ok("error: unrecognized subcommand\n".to_owned())]
    {
        let mut vm = FakeVm { reply, ran: vec![] };
        let rows = sign_out(&mut vm, &["claude", "codex"]);
        assert_eq!(rows.len(), 2);
        assert!(!answer("vm_a", &rows).1);
        assert!(lines("vm_a", &rows)[0].starts_with("claude: NOT signed out"));
    }
    assert!(!answer("vm_a", &[]).1, "no rows is not ok");
}

#[test]
fn the_verb_says_it_needs_autocloud() {
    assert!(OFF.contains("cloud") && OFF.contains("autoCloud"));
    assert!(HELP.starts_with("cmux vm logout VM"));
}
