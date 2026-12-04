//! `cmux machine resize SIZE|--vcpu N --mem GIB --disk GIB --for WHY [--apply now|pause] [--json]`:
//! the agent on a cmux Cloud machine sets THIS machine's size, up or down.
//!
//! Leo, 2026-12-03: "can the agent resize their own vm", then "they shuold be able to". And
//! 2026-12-01: "they can manually resize themselves if they want".
//!
//! The ask goes over this machine's agent socket (`cmux-host` `cloud/machine_resize.rs`), which
//! reads what the machine uses, refuses a target that does not hold it, and sends
//! `cloud.vm.machine.resize` as the machine's own `vm` install: no person's token, and the
//! machine is always this one. A grow is live, within the person's plan and spending cap. A
//! shrink restarts the machine's processes, so without `--apply` it answers `confirm_restart` and
//! changes nothing. A change is shown in every chat on the machine ("Resized to L (...) by the
//! agent: why"), through `acpmux host notice`.

use std::io::Write;
use std::time::Duration;

use cmux_host::cloud::machine_resize::{chat_line, check_ask};
use serde_json::{Map, Value, json};

use super::OutputMode;

/// One platform op answers it.
const ASK_BOUND: Duration = Duration::from_secs(90);

pub(super) const USAGE: &str = "usage: cmux machine resize SIZE --for \"why\" [--apply now|pause] [--json]\n\
       cmux machine resize [--vcpu N] [--mem GIB] [--disk GIB] --for \"why\" [--apply now|pause]\n\n\
Resize this cmux Cloud machine. SIZE: S (2 vCPU, 4 GiB, 16 GiB disk), M (4, 8, 32), L (8, 16, 64),\n\
L+ (12, 24, 96), XL (16, 32, 128), 2XL (32, 64, 128). A grow is live, within the person's plan and\n\
spending cap: nothing restarts. A shrink restarts this machine's processes, the chats' too: with\n\
no --apply it says so and changes nothing; --apply now shrinks now, --apply pause at the next\n\
pause. A size smaller than what runs or is stored now is refused. Run it on the Cloud machine\n\
itself: it speaks as the machine, with no sign-in.";

/// `16`, `16GiB`, `16g` as a whole number.
fn whole(name: &str, raw: &str) -> Result<u64, String> {
    raw.trim()
        .trim_end_matches(|c: char| c.is_ascii_alphabetic())
        .parse::<u64>()
        .map_err(|_| format!("--{name} takes a whole number, not `{raw}`"))
}

/// The words after `machine resize`, as the socket line's object.
pub(super) fn parse(rest: &[String]) -> Result<Map<String, Value>, String> {
    let mut ask = Map::new();
    let mut words = rest.iter();
    while let Some(word) = words.next() {
        let (flag, inline) = match word.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (word.as_str(), None),
        };
        let mut value = |name: &str| {
            inline
                .clone()
                .or_else(|| words.next().cloned())
                .ok_or_else(|| format!("--{name} needs a value"))
        };
        match flag {
            "--size" => {
                let size = value("size")?;
                ask.insert("size".into(), json!(size));
            }
            "--vcpu" | "--cpu" => {
                ask.insert("vcpu".into(), json!(whole("vcpu", &value("vcpu")?)?));
            }
            "--mem" | "--memory" => {
                ask.insert("mem_gib".into(), json!(whole("mem", &value("mem")?)?));
            }
            "--disk" => {
                ask.insert("disk_gib".into(), json!(whole("disk", &value("disk")?)?));
            }
            "--apply" => {
                let apply = value("apply")?;
                ask.insert("apply".into(), json!(apply));
            }
            "--now" => {
                ask.insert("apply".into(), json!("now"));
            }
            "--at-pause" => {
                ask.insert("apply".into(), json!("pause"));
            }
            "--for" | "--why" => {
                ask.insert("for".into(), json!(value("for")?));
            }
            other if !other.starts_with('-') && !ask.contains_key("size") => {
                ask.insert("size".into(), json!(other));
            }
            other => return Err(format!("unknown option `{other}`\n\n{USAGE}")),
        }
    }
    if !ask.contains_key("for") {
        return Err(format!("--for is required: say why this size\n\n{USAGE}"));
    }
    check_ask(&Value::Object(ask.clone())).map_err(|why| format!("{why}\n\n{USAGE}"))?;
    Ok(ask)
}

/// The exit code for an answer: 0 when the size changed, is set for the next pause or already
/// is it; 3 otherwise (a shrink to confirm, a refusal).
pub(super) fn exit_code(reply: &Value) -> i32 {
    match reply.get("outcome").and_then(Value::as_str) {
        Some("resized" | "shrinking" | "scheduled" | "same") => 0,
        _ => 3,
    }
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command_args.as_slice() else { return None };
    if scope != "machine" || verb != "resize" {
        return None;
    }
    if rest.iter().any(|w| w == "--help" || w == "-h") {
        println!("{USAGE}");
        return Some(0);
    }
    let fail = |code: &str, message: &str, exit: i32| {
        super::app::failure(code, &format!("cmux: {message}"), global.output, exit)
    };
    let ask = match parse(rest) {
        Ok(ask) => ask,
        Err(message) => return Some(fail("usage", &message, 2)),
    };
    Some(send(&ask, global.output, &mut std::io::stdout(), &fail))
}

#[cfg(unix)]
fn send(
    ask: &Map<String, Value>,
    output: OutputMode,
    out: &mut dyn Write,
    fail: &dyn Fn(&str, &str, i32) -> i32,
) -> i32 {
    let line = json!({ "machine_resize": Value::Object(ask.clone()) });
    let agent = cmux_apps::system::AgentSocket::default();
    match agent.ask(&line, ASK_BOUND) {
        Ok(reply) => {
            let why = ask.get("for").and_then(Value::as_str).unwrap_or("");
            if let Some(text) = chat_line(&reply, why) {
                notice(&text);
            }
            print(&reply, output, out)
        }
        Err(refused) => fail(&refused.code, &refused.message, 1),
    }
}

#[cfg(not(unix))]
fn send(
    _: &Map<String, Value>,
    _: OutputMode,
    _: &mut dyn Write,
    fail: &dyn Fn(&str, &str, i32) -> i32,
) -> i32 {
    fail("machine.unavailable", "run `cmux machine resize` on a cmux Cloud machine", 1)
}

/// One muted line in every chat on this machine (`acpmux host notice`); a machine without acpmux
/// or its daemon shows nothing, and the answer is the same.
#[cfg(unix)]
fn notice(text: &str) {
    let acpmux = std::env::var_os("ACPMUX_BIN")
        .map(std::path::PathBuf::from)
        .filter(|p| p.is_file())
        .or_else(|| {
            let shipped = std::path::Path::new("/opt/cmux/current/bin/acpmux");
            shipped.is_file().then(|| shipped.to_path_buf())
        })
        .unwrap_or_else(|| "acpmux".into());
    let child = std::process::Command::new(acpmux)
        .args(["host", "notice", "--text", text])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn();
    if let Ok(mut child) = child {
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while std::time::Instant::now() < deadline {
            if !matches!(child.try_wait(), Ok(None)) {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
    }
}

pub(super) fn print(reply: &Value, output: OutputMode, out: &mut dyn Write) -> i32 {
    let written = match output {
        OutputMode::Human => writeln!(out, "{}", super::machine_request::human(reply)),
        OutputMode::Json | OutputMode::JsonLines => {
            let mut value = reply.clone();
            if let Some(map) = value.as_object_mut() {
                map.remove("ok");
            }
            writeln!(out, "{value}")
        }
        OutputMode::Quiet => Ok(()),
    };
    if written.is_err() {
        return 1;
    }
    exit_code(reply)
}

#[cfg(test)]
#[path = "machine_resize_tests.rs"]
mod tests;
