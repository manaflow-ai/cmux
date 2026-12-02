//! `cmux machine preview PORT [--json]`: the agent on a cmux Cloud machine gets a one-day link,
//! anyone can open, to a server listening on PORT on this machine.
//!
//! The ask goes over this machine's agent socket (`cmux-host` `cloud/machine_preview.rs`), which
//! asks the platform as the machine's own `vm` install, for this machine only, as
//! `cmux machine request` does: no person's token.

use std::io::Write;
use std::time::Duration;

use serde_json::{Value, json};

use super::OutputMode;

/// Two platform requests answer it.
const ASK_BOUND: Duration = Duration::from_secs(90);

pub(super) const USAGE: &str = "usage: cmux machine preview PORT [--json]\n\n\
A one-day link, anyone can open, to a server listening on PORT on this cmux Cloud machine.\n\
Run it on the Cloud machine itself: it speaks as the machine, with no sign-in.";

/// The words after `machine preview`.
pub(super) fn parse(rest: &[String]) -> Result<u16, String> {
    match rest {
        [port] => port
            .parse::<u16>()
            .ok()
            .filter(|p| *p != 0)
            .ok_or_else(|| format!("PORT is 1 to 65535, not `{port}`\n\n{USAGE}")),
        _ => Err(USAGE.to_owned()),
    }
}

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command_args) = super::parse_globals(args).ok()?;
    let [scope, verb, rest @ ..] = command_args.as_slice() else { return None };
    if scope != "machine" || verb != "preview" {
        return None;
    }
    if rest.iter().any(|w| w == "--help" || w == "-h") {
        println!("{USAGE}");
        return Some(0);
    }
    let fail = |code: &str, message: &str, exit: i32| {
        super::app::failure(code, &format!("cmux: {message}"), global.output, exit)
    };
    let port = match parse(rest) {
        Ok(port) => port,
        Err(message) => return Some(fail("usage", &message, 2)),
    };
    Some(send(port, global.output, &mut std::io::stdout(), &fail))
}

#[cfg(unix)]
fn send(
    port: u16,
    output: OutputMode,
    out: &mut dyn Write,
    fail: &dyn Fn(&str, &str, i32) -> i32,
) -> i32 {
    let line = json!({ "machine_preview": {"port": port} });
    let agent = cmux_apps::system::AgentSocket::default();
    match agent.ask(&line, ASK_BOUND) {
        Ok(reply) => print(&reply, output, out),
        Err(refused) => fail(&refused.code, &refused.message, 1),
    }
}

#[cfg(not(unix))]
fn send(_: u16, _: OutputMode, _: &mut dyn Write, fail: &dyn Fn(&str, &str, i32) -> i32) -> i32 {
    fail("machine.unavailable", "run `cmux machine preview` on a cmux Cloud machine", 1)
}

pub(super) fn print(reply: &Value, output: OutputMode, out: &mut dyn Write) -> i32 {
    let shared = reply.get("outcome").and_then(Value::as_str) == Some("shared");
    let written = match output {
        OutputMode::Human if shared => writeln!(
            out,
            "{}\n{}",
            reply.get("url").and_then(Value::as_str).unwrap_or_default(),
            reply.get("message").and_then(Value::as_str).unwrap_or_default()
        ),
        OutputMode::Human => writeln!(
            out,
            "cmux: {}",
            reply.pointer("/error/message").and_then(Value::as_str).unwrap_or("no link")
        ),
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
    if shared { 0 } else { 3 }
}

#[cfg(test)]
mod tests {
    use super::{parse, print};
    use crate::cli::OutputMode;
    use serde_json::json;

    #[test]
    fn port_parses_and_the_link_prints() {
        assert_eq!(parse(&["3000".to_owned()]), Ok(3000));
        assert!(parse(&["0".to_owned()]).is_err());
        assert!(parse(&[]).is_err());
        let mut out = Vec::new();
        let reply =
            json!({"ok": true, "outcome": "shared", "url": "https://p.example/x", "message": "m"});
        assert_eq!(print(&reply, OutputMode::Human, &mut out), 0);
        assert_eq!(String::from_utf8(out).unwrap(), "https://p.example/x\nm\n");
        let mut out = Vec::new();
        let refused = json!({"ok": false, "error": {"code": "preview.port", "message": "no link"}});
        assert_eq!(print(&refused, OutputMode::Human, &mut out), 3);
    }
}
