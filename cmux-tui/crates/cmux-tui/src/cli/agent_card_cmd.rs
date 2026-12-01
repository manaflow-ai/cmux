//! `cmux capabilities` and `cmux machine info`: what cmux lets an agent do in a chat here and this
//! machine's numbers, the card a new chat gets in its system context (acpmux `agent_card.rs`). On
//! a cmux Cloud machine, `machine info` adds the machine's own Cloud record (name, size, state,
//! idle pause), read by the machine itself over its agent socket (cmux-host
//! `cloud/machine_self.rs`, acpmux `machine_self.rs`).
//!
//! Leo, 2026-12-01: "one of the big advantages that we have is that we can allow the agent that's
//! inside our VMs to know where they are, what they can do, what capabilities there are".

use std::path::PathBuf;

use super::OutputMode;

pub(super) fn run_if_requested(args: &[String]) -> Option<i32> {
    let (global, command) = super::parse_globals(args).ok()?;
    let json_flag = command.iter().any(|w| w == "--json");
    let words: Vec<&str> = command.iter().map(String::as_str).filter(|w| *w != "--json").collect();
    let what = match words.as_slice() {
        ["capabilities"] => "capabilities",
        ["machine", "info"] => "machine",
        _ => return None,
    };
    let json = json_flag || matches!(global.output, OutputMode::Json | OutputMode::JsonLines);
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
    let card = acpmux::agent_card::cli(what, json, &cwd);
    // On a Cloud machine, `machine info` adds the machine's own Cloud record (name, size, state,
    // idle pause), read by the machine itself (cmux-host `cloud/machine_self.rs`).
    match (what, cloud_machine_record()) {
        ("machine", Some(part)) if json => {
            let mut value: serde_json::Value = serde_json::from_str(&card).unwrap_or_default();
            if let Some(map) = value.as_object_mut() {
                map.insert("cloud".to_owned(), part);
            }
            println!("{}", serde_json::to_string_pretty(&value).unwrap_or(card));
        }
        ("machine", Some(part)) => println!("{card}\n{}", acpmux::machine_self::line(&part)),
        _ => println!("{card}"),
    }
    Some(0)
}

/// This Cloud machine's record over its agent socket, or `None` off a Cloud machine.
#[cfg(unix)]
fn cloud_machine_record() -> Option<serde_json::Value> {
    if !acpmux::cloud_host::is_cloud_vm() {
        return None;
    }
    let agent = cmux_apps::system::AgentSocket::default();
    let reply =
        match agent.ask(&acpmux::machine_self::ask_line(), std::time::Duration::from_secs(10)) {
            Ok(reply) => reply,
            Err(refused) => serde_json::json!({"ok": false, "error": {
                "code": refused.code, "message": refused.message,
            }}),
        };
    Some(acpmux::machine_self::part(&reply))
}

#[cfg(not(unix))]
fn cloud_machine_record() -> Option<serde_json::Value> {
    None
}
