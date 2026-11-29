//! `cmux vm logout --machine vm_… [--provider claude|codex|gemini|all] [--json]`: break glass.
//! Signs the person's agent VM out of an agent provider, and reads back that no login stays (G4
//! of cmuxterm-hq docs/findings/2026-11-29-autocloud-first-run-cases.md).
//!
//! Leo, 2026-11-29: "then you have your claude or chatgpt or gemini go on there. and then new chats
//! the user starts would use that existing login and simply spin up another one." and "the user can
//! also have a few break glass in case of emergency type things if they want to, too". The login
//! was made on the agent VM by the provider's own CLI and is only there; this takes it off again.
//!
//! It runs `cmux-tui acp --json machine-logout --provider P` on the machine, as its work user
//! (acpmux `cli/machine_logout.rs`): each CLI's own logout, its login files removed, and the
//! readback. With the machine's daemon running, every chat there reads its sign-in again, so its
//! card shows signed out. Same routes as `cmux cloud machine-auth` (`cloud_machine_auth::Route`):
//! the app's `cloud exec`, or `machine access exec` with `CMUX_CLOUD_ACCESS_TOKEN`. Behind
//! `cloud.autoCloud` (default off). Paths only, never a value. Exit 0 when every provider is signed
//! out, 1 when any is not or the machine cannot answer, 2 for a usage error.

use serde_json::{Value, json};

use super::cloud_machine_auth::Route;
use super::cloud_start_chat::{Runner, self_runner, step_result};
use super::{GlobalArgs, OutputMode};

pub(super) const USAGE: &str =
    "usage: cmux vm logout --machine VM_ID [--provider claude|codex|gemini|all] [--json]

Break glass: sign your agent VM out of an agent provider. On the VM it runs each
provider CLI's own logout, removes that CLI's login files, and reads back that no
login stays. Chats there then show the provider signed out. Prints paths only,
never a value.

  --machine VM_ID    the agent VM (also --target machine:VM_ID)
  --provider P       claude, codex, gemini or all (default all)

Needs cloud.autoCloud on in cmux-next.json. With CMUX_CLOUD_ACCESS_TOKEN set (and no
--app-socket) it needs no app (`cmux machine access exec`, team CMUX_CLOUD_TEAM).

JSON: {machine_id, ok, daemon, providers: [{provider, signedIn: false, cliLogout,
       removed: [PATH]} | {provider, signedIn: null, reason, error}]}
Exit 0 when every provider is signed out, 1 when not.
";

const PROVIDERS: [&str; 4] = ["claude", "codex", "gemini", "all"];

/// What the command asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Ask {
    pub machine: String,
    pub provider: &'static str,
}

/// The machine-side command for `provider` (one of [`PROVIDERS`], so nothing is quoted), as the
/// work user when the exec runs as root, like `machine_route::GUEST`.
pub(super) fn guest(provider: &str) -> String {
    format!(
        "c=/home/cmux/.cmux/bin/cmux-tui; [ -x \"$c\" ] || c=cmux-tui; \
if [ \"$(id -u)\" = 0 ] && id cmux >/dev/null 2>&1; then \
set -- setpriv --reuid=cmux --regid=cmux --init-groups env HOME=/home/cmux USER=cmux LOGNAME=cmux; \
else set --; fi; \"$@\" \"$c\" acp --json machine-logout --provider {provider} 2>/dev/null; true"
    )
}

/// `Some(exit code)` when `args` is `vm logout …` (or the old `machine logout …`).
pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, rest) = verb_args(args)?;
    let mut output = global.output;
    let ask = match parse(&rest, &mut output) {
        Ok(Some(ask)) => ask,
        Ok(None) => {
            print!("{USAGE}");
            return Some(0);
        }
        Err(message) => {
            return Some(super::app::failure(
                "usage.invalid",
                &format!("cmux: {message}\n{USAGE}"),
                output,
                2,
            ));
        }
    };
    if cmux_tui_core::user_settings::auto_cloud() != Some(true) {
        return Some(super::wire::print_local_error(&off(), output, 1));
    }
    Some(run(&global, output, &ask))
}

/// The refusal while `cloud.autoCloud` is off.
pub(super) fn off() -> Value {
    json!({
        "code": "auto_cloud.off",
        "message": "cmux vm logout is part of Auto Cloud, which is off. Turn it on with \"cloud\": {\"autoCloud\": true} in cmux-next.json, then run it again.",
        "retryable": false,
    })
}

/// The globals and the verb's words when `args` is `vm logout …` or `machine logout …`. A
/// `--machine` before the noun names the machine too, as for `cloud machine-auth`.
pub(super) fn verb_args(args: &[String]) -> Option<(GlobalArgs, Vec<String>)> {
    let (global, command_args) = super::parse_action_globals(args).ok()?;
    let [noun, verb, rest @ ..] = command_args.as_slice() else { return None };
    if !matches!(noun.as_str(), "vm" | "machine") || verb != "logout" {
        return None;
    }
    let mut rest = rest.to_vec();
    let named = rest.iter().any(|w| {
        ["--machine", "--target"]
            .iter()
            .any(|flag| w == flag || w.strip_prefix(flag).is_some_and(|tail| tail.starts_with('=')))
    });
    if let Some(machine) = global.machine.clone().filter(|_| !named) {
        rest.extend(["--machine".to_owned(), machine]);
    }
    Some((global, rest))
}

/// The machine and provider, `None` for `--help`.
pub(super) fn parse(words: &[String], output: &mut OutputMode) -> Result<Option<Ask>, String> {
    let mut machine = None;
    let mut provider = "all";
    let mut it = words.iter();
    while let Some(word) = it.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((f, v)) if f.starts_with("--") => (f, Some(v.to_owned())),
            _ => (word.as_str(), None),
        };
        let mut value =
            || inline.clone().or_else(|| it.next().cloned()).ok_or(format!("{flag} needs a value"));
        match flag {
            "-h" | "--help" => return Ok(None),
            "--json" => *output = OutputMode::Json,
            "--provider" => {
                let value = value()?;
                provider = PROVIDERS
                    .into_iter()
                    .find(|p| *p == value.trim())
                    .ok_or(format!("--provider {value:?}: one of claude, codex, gemini, all"))?;
            }
            "--machine" | "--target" => {
                let value = value()?;
                let id = value.strip_prefix("machine:").unwrap_or(&value).trim().to_owned();
                if id.is_empty()
                    || !id.chars().all(|c| c.is_ascii_alphanumeric() || "-_".contains(c))
                {
                    return Err(format!("{flag} {value:?}: a machine id such as vm_…"));
                }
                machine = Some(id);
            }
            other => return Err(format!("unknown argument {other:?}")),
        }
    }
    let machine = machine.ok_or_else(|| "--machine is required".to_owned())?;
    Ok(Some(Ask { machine, provider }))
}

fn route_args(route: &Route, machine: &str, guest: &str) -> Vec<String> {
    let target = format!("machine:{machine}");
    match route {
        Route::App => ["cloud", "exec", "--target", target.as_str(), "--command", guest, "--json"]
            .map(str::to_owned)
            .to_vec(),
        Route::Direct { team } => {
            let mut args: Vec<String> = [
                "--json",
                "machine",
                "access",
                "exec",
                "--target",
                target.as_str(),
                "--timeout-ms",
                "120000",
            ]
            .map(str::to_owned)
            .to_vec();
            if let Some(team) = team {
                args.extend(["--team".to_owned(), team.clone()]);
            }
            args.extend(["--".to_owned(), guest.to_owned()]);
            args
        }
    }
}

fn reply_error(code: &str, message: &str, machine: &str) -> Value {
    json!({"code": code, "message": message, "retryable": false, "details": {"machine_id": machine}})
}

/// The machine's report with its id, or the error object.
pub(super) fn ask(runner: &mut dyn Runner, ask: &Ask, route: &Route) -> Result<Value, Value> {
    let result = step_result(&runner.cmux(&route_args(route, &ask.machine, &guest(ask.provider))))?;
    let stdout = result.get("stdout").and_then(Value::as_str).unwrap_or_default();
    if stdout.trim().is_empty() {
        return Err(reply_error(
            "machine_logout.unsupported",
            "This machine's cmux-tui cannot sign out its providers: its build predates that command. Update the machine and run it again.",
            &ask.machine,
        ));
    }
    let report = stdout
        .lines()
        .rev()
        .find_map(|line| serde_json::from_str::<Value>(line.trim()).ok().filter(Value::is_object))
        .filter(|report| report.get("providers").is_some_and(Value::is_array));
    let Some(mut report) = report else {
        return Err(reply_error(
            "machine_logout.invalid_reply",
            "The machine answered something other than its sign-out report.",
            &ask.machine,
        ));
    };
    if let Some(fields) = report.as_object_mut() {
        fields.insert("machine_id".to_owned(), json!(ask.machine));
    }
    Ok(report)
}

/// Human lines for a report.
pub(super) fn lines(report: &Value) -> Vec<String> {
    let rows = report["providers"].as_array().cloned().unwrap_or_default();
    let mut out: Vec<String> = rows
        .iter()
        .map(|row| {
            let name = row["provider"].as_str().unwrap_or("?");
            if row["signedIn"] == false {
                let removed = row["removed"].as_array().map_or(0, Vec::len);
                format!("{name}: signed out ({removed} login file(s) removed)")
            } else {
                format!("{name}: NOT signed out: {}", row["error"].as_str().unwrap_or("unknown"))
            }
        })
        .collect();
    let ok = report["ok"] == true;
    out.push(if ok { "ok: no provider login stays on the machine" } else { "not ok" }.to_owned());
    out
}

fn run(global: &GlobalArgs, output: OutputMode, request: &Ask) -> i32 {
    let mut runner = self_runner(global);
    let route = Route::choose(global, |key| std::env::var(key).ok());
    match ask(&mut runner, request, &route) {
        Err(error) => super::wire::print_local_error(&error, output, 1),
        Ok(report) => {
            if output == OutputMode::Human {
                for line in lines(&report) {
                    println!("{line}");
                }
            } else {
                println!("{report}");
            }
            if report["ok"] == true { 0 } else { 1 }
        }
    }
}

#[cfg(test)]
#[path = "vm_logout_tests.rs"]
mod tests;
