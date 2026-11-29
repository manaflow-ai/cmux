//! `cmux vm logout VM [--agent claude|codex|gemini]...`: sign the person's agent VM out of its
//! harness logins, the break-glass for a login that should not stay there (Leo, 2026-11-29:
//! "the user can also have a few break glass in case of emergency type things"). Behind the
//! hidden setting `cloud.autoCloud` (default off), as all of AutoCloud's first run is.
//!
//! A login lives only on the agent VM, made there by the provider's own sign-in run by the
//! unmodified CLI (RFD 0144; cmuxterm-hq docs/findings/2026-11-29-autocloud-first-run-cases.md,
//! gap G4). cmux never holds it, so this only asks the VM, over the VM API's exec ([`Guest`]), to
//! run its own break-glass, `acpmux machine-logout` (acpmux `cli/machine_logout.rs`): each CLI's
//! own logout, its login files removed, and a read-back that none stays. This side holds no
//! logic of its own: it names the providers and shows the VM's report.

#[cfg(test)]
#[path = "vm_logout_tests.rs"]
mod tests;

use serde_json::{Value, json};

use super::vm_bootstrap::Guest;

pub(super) const HELP: &str = "\
cmux vm logout VM [--agent claude|codex|gemini]... [--json]

Signs VM, your agent VM, out of its agents' logins: each CLI's own logout runs there, its login
files go, and VM reads back that none stays. With no --agent, all three. New chats on VM ask
you to sign in again. Your cmux sign-in and the VM itself stay.

Needs AutoCloud on (`\"cloud\": {\"autoCloud\": true}` in your settings).
";

/// The setting this verb stays behind.
pub(super) const OFF: &str = "cmux vm logout needs AutoCloud, which is off: set \
`\"cloud\": {\"autoCloud\": true}` in your settings first";

/// The agents whose login lives on the agent VM, the order a bare `cmux vm logout` names them.
pub(super) const AGENTS: [&str; 3] = ["claude", "codex", "gemini"];

/// What `cmux vm logout` was asked.
#[derive(Debug, PartialEq, Eq)]
pub(super) struct Args {
    pub(super) vm_id: String,
    /// Empty: every agent.
    pub(super) agents: Vec<&'static str>,
}

/// `VM [--agent A]...` (`--agent=A` too; each once, in the order given).
pub(super) fn parse(tail: &[String]) -> Result<Args, String> {
    let mut vm_id = None;
    let mut agents = Vec::new();
    let mut words = tail.iter();
    while let Some(word) = words.next() {
        let value = if word == "--agent" {
            Some(words.next().ok_or("--agent needs claude, codex or gemini")?.as_str())
        } else {
            word.strip_prefix("--agent=")
        };
        if let Some(value) = value {
            let agent = AGENTS
                .into_iter()
                .find(|a| *a == value)
                .ok_or_else(|| format!("--agent {value}: one of claude, codex, gemini"))?;
            if !agents.contains(&agent) {
                agents.push(agent);
            }
        } else if word.starts_with('-') {
            return Err(format!("{word}: not an option of cmux vm logout"));
        } else if vm_id.replace(word.clone()).is_some() {
            return Err("cmux vm logout takes one VM".into());
        }
    }
    let vm_id = vm_id.ok_or("cmux vm logout VM: name your agent VM")?;
    Ok(Args { vm_id, agents })
}

/// The VM-side commands: one `acpmux machine-logout` per agent asked, or one for all.
pub(super) fn commands(agents: &[&str]) -> Vec<String> {
    if agents.is_empty() {
        return vec!["acpmux --json machine-logout --provider all".to_owned()];
    }
    agents.iter().map(|a| format!("acpmux --json machine-logout --provider {a}")).collect()
}

/// The VM's report rows of one run, or one row saying why there is none.
fn rows(agents: &[&str], ran: Result<String, String>) -> Vec<Value> {
    let failed = |why: String| -> Vec<Value> {
        let names = if agents.is_empty() { AGENTS.as_slice() } else { agents };
        names
            .iter()
            .map(|a| json!({"provider": a, "signedIn": Value::Null, "error": why}))
            .collect()
    };
    let stdout = match ran {
        Ok(stdout) => stdout,
        Err(why) => return failed(why),
    };
    // The report is the last JSON line (acpmux may print a notice before it).
    let report = stdout.lines().rev().find_map(|l| serde_json::from_str::<Value>(l.trim()).ok());
    match report.as_ref().and_then(|r| r["providers"].as_array()) {
        Some(rows) => rows.clone(),
        None => failed(match report {
            Some(r) => r["error"]["message"]
                .as_str()
                .or(r["error"].as_str())
                .unwrap_or("the VM's acpmux gave no report")
                .to_owned(),
            None => "the VM's acpmux gave no report (an acpmux without machine-logout?)".to_owned(),
        }),
    }
}

/// Runs the break-glass on the VM: every agent's report row.
pub(super) fn sign_out(guest: &mut dyn Guest, agents: &[&'static str]) -> Vec<Value> {
    let mut out = Vec::new();
    for (i, command) in commands(agents).iter().enumerate() {
        let asked = if agents.is_empty() { &[][..] } else { &agents[i..=i] };
        let ran = guest.exec(command).map(|ran| ran.stdout);
        out.extend(rows(asked, ran));
    }
    out
}

/// The answer: `ok` only when every row reads signed out.
pub(super) fn answer(vm_id: &str, rows: &[Value]) -> (Value, bool) {
    let ok = !rows.is_empty() && rows.iter().all(|row| row["signedIn"] == false);
    (json!({"ok": ok, "vm": vm_id, "providers": rows}), ok)
}

/// One line per agent for a person.
pub(super) fn lines(vm_id: &str, rows: &[Value]) -> Vec<String> {
    rows.iter()
        .map(|row| {
            let name = row["provider"].as_str().unwrap_or("?");
            if row["signedIn"] == false {
                format!("{name}: signed out of {vm_id}")
            } else {
                let why = row["error"].as_str().unwrap_or("its login is still there");
                format!("{name}: NOT signed out of {vm_id}: {why}")
            }
        })
        .collect()
}

pub(super) fn run(tail: &[String], json_output: bool, env: &dyn Fn(&str) -> Option<String>) -> i32 {
    let fail = |message: &str, code| {
        if json_output {
            println!("{}", json!({"ok": false, "error": message}));
        } else {
            eprintln!("cmux: {message}");
        }
        code
    };
    if tail.iter().any(|w| matches!(w.as_str(), "-h" | "--help" | "help")) {
        print!("{HELP}");
        return 0;
    }
    if !acpmux::fork_place::enabled() {
        return fail(OFF, 2);
    }
    let args = match parse(tail) {
        Ok(args) => args,
        Err(message) => return fail(&message, 2),
    };
    let rows = match super::vm_tailnet::with_guest(&args.vm_id, env, |guest| {
        Ok(sign_out(guest, &args.agents))
    }) {
        Ok(rows) => rows,
        Err(message) => return fail(&message, 1),
    };
    let (value, ok) = answer(&args.vm_id, &rows);
    if json_output {
        println!("{value}");
    } else {
        for line in lines(&args.vm_id, &rows) {
            println!("{line}");
        }
    }
    if ok { 0 } else { 1 }
}
