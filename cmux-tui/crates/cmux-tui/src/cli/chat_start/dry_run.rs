//! `cmux chat --dry-run …`: where the start would run (the target, the machine, the folder and
//! the harness) and the command it would run, with nothing started, cloned, copied or sent
//! (Leo, 2026-11-29: "autocloud needs to be able to be at least as good if not better than lane
//! start"; "now we need to have stuff better for autocloud").
//!
//! The route is the real one, read as the start reads it (the catalog, the sign-in, your Cloud
//! VMs, Auto's placement); every check the start makes of its arguments runs too, through the
//! same word builders, so a start the dry run accepts is one the start accepts, and one it
//! refuses is refused with the same words and exit code.

use std::path::Path;

use serde_json::{Value, json};

use super::super::cloud_start_chat::Machine;
use super::super::{GlobalArgs, OutputMode, UsageError};
use super::{Route, Start, hybrid_start, joined};

/// The prompt stands in for one `-` would read from stdin, which a dry run leaves unread.
const STDIN_PROMPT: &str = "<the prompt from stdin>";

/// Prints the plan for `start` on `route` and returns the exit code: 0, or the start's own
/// refusal (2 for its arguments).
pub(super) fn run(global: &GlobalArgs, start: &Start, route: &Route) -> i32 {
    match plan(global, start, route) {
        Ok(plan) => {
            print(&plan, global.output);
            0
        }
        Err(error) => super::usage_failure(&error, global.output),
    }
}

/// The plan as one JSON value: what the start would do, with `started: false`.
pub(super) fn plan(global: &GlobalArgs, start: &Start, route: &Route) -> Result<Value, UsageError> {
    let mut start = start.clone();
    let from_stdin = start.prompt.as_deref() == Some("-");
    if from_stdin {
        start.prompt = Some(STDIN_PROMPT.to_owned());
    }
    let (kind, machine, folder, command) = match route {
        Route::Here => {
            super::here_preflight(&start)?;
            super::super::agents::chat_control::checked_attachments(&start.attach)
                .map_err(|failure| UsageError::new(message(&failure.error)))?;
            let folder = here_folder(&mut start)?;
            let mut words = super::global_words(global);
            words.extend(["agents", "chat", "new"].map(str::to_owned));
            words.extend(super::new_words(&start, start.prompt.clone())?);
            ("here", json!({"kind": "this_machine"}), folder, words)
        }
        Route::Cloud(machine) => {
            let words = super::cloud_words(&start, machine)?;
            let mut command = super::global_words(global);
            command.extend(["cloud", "start-chat"].map(str::to_owned));
            command.extend(words);
            ("cloud", cloud_machine(machine), cloud_folder(&start), command)
        }
        Route::Peer(peer) => {
            let words = super::peer_words(&super::global_words(global), &start, peer)?;
            let folder = match &start.cwd {
                Some(cwd) => json!({"kind": "cwd", "path": cwd}),
                None => json!({"kind": "machine_default", "on": peer}),
            };
            ("peer", json!({"kind": "peer", "name": peer}), folder, words)
        }
        Route::Joined(machine) => {
            let name = joined::chat_name(&start, "xxxx");
            let words = joined::start_words(&start, machine, &name)?;
            let folder = match &start.cwd {
                Some(cwd) => json!({"kind": "cwd", "path": cwd}),
                None => json!({"kind": "machine_default", "on": machine.name}),
            };
            let machine = json!({"kind": "joined", "name": machine.name, "host": machine.host,
                                 "id": machine.id, "placement": machine.placement()});
            ("joined", machine, folder, words)
        }
    };
    let hybrid = match route {
        Route::Cloud(machine) => Value::Bool(
            hybrid_start::takes(
                &start,
                machine,
                start.attach.is_empty() || hybrid_start::attach_on(),
            )
            .is_some()
                && hybrid_start::flag() != Some(false)
                && !super::agent_cloud::agent_caller(|name| std::env::var(name).ok()),
        ),
        _ => Value::Null,
    };
    Ok(json!({
        "dry_run": true,
        "started": false,
        "target": start.on.as_deref().unwrap_or("auto"),
        "route": kind,
        "machine": machine,
        "folder": folder,
        "harness": start.agent.as_deref().unwrap_or("claude"),
        "model": start.model,
        "effort": start.effort,
        "mode": start.mode,
        "name": start.name,
        "prompt": if from_stdin { json!({"from": "stdin"}) }
                  else { start.prompt.as_ref().map_or(Value::Null, |text| json!({"text": text})) },
        "attach": start.attach,
        "wait": start.wait,
        // Whether a Cloud chat may start here at once and move once its machine is up (the
        // hybrid start; the plan is read only when it starts: `cmux cloud hybrid-status`).
        "may_start_here_first": hybrid,
        "command": command,
    }))
}

/// A chat here's folder, with `start.cwd` set to `--repo`'s clone folder as the start sets it.
fn here_folder(start: &mut Start) -> Result<Value, UsageError> {
    let Some(repo) = start.repo.clone() else {
        return Ok(match &start.cwd {
            Some(cwd) => json!({"kind": "cwd", "path": cwd}),
            None => json!({"kind": "machine_default"}),
        });
    };
    let dir = super::repo_dir(start, &repo)?;
    let exists = dir.join(".git").exists();
    start.cwd = Some(dir.to_string_lossy().into_owned());
    Ok(json!({"kind": "repo", "repo": repo.display(), "url": repo.url(), "ref": repo.r#ref,
              "path": dir, "cloned_already": exists}))
}

fn cloud_folder(start: &Start) -> Value {
    if let Some(from) = &start.from_folder {
        let path = Path::new(from);
        let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
        return json!({"kind": "copy", "from": absolute});
    }
    if let Some(cwd) = &start.cwd {
        return json!({"kind": "cwd", "path": cwd});
    }
    if start.no_folder {
        return json!({"kind": "no_folder"});
    }
    json!({"kind": "new_empty"})
}

fn cloud_machine(machine: &Machine) -> Value {
    match machine {
        Machine::New => json!({"kind": "new_vm"}),
        Machine::Target(id) => json!({"kind": "vm", "id": id}),
        Machine::Named(name) => json!({"kind": "named_vm", "name": name}),
    }
}

fn message(error: &Value) -> String {
    error.get("message").and_then(Value::as_str).unwrap_or("an --attach file is refused").to_owned()
}

fn print(plan: &Value, output: OutputMode) {
    match output {
        OutputMode::Json | OutputMode::JsonLines => {
            println!("{}", serde_json::to_string(plan).unwrap_or_default());
        }
        OutputMode::Quiet => {}
        OutputMode::Human => print!("{}", human(plan)),
    }
}

/// The plan as lines a person reads: nothing started, then where it would run.
pub(super) fn human(plan: &Value) -> String {
    let text = |value: &Value| match value {
        Value::String(text) => text.clone(),
        Value::Null => "-".to_owned(),
        other => other.to_string(),
    };
    let machine = &plan["machine"];
    let machine = match machine["kind"].as_str() {
        Some("this_machine") => "this machine".to_owned(),
        Some("new_vm") => "a new Cloud VM".to_owned(),
        Some("vm") => format!("your Cloud VM {}", text(&machine["id"])),
        Some("named_vm") => format!("the Cloud VM named {}", text(&machine["name"])),
        Some("peer") => format!("peer {}", text(&machine["name"])),
        Some("joined") => {
            format!("joined machine {} ({})", text(&machine["name"]), text(&machine["host"]))
        }
        _ => text(machine),
    };
    let folder = &plan["folder"];
    let folder = match folder["kind"].as_str() {
        Some("repo") => format!(
            "{} cloned to {}{}",
            text(&folder["repo"]),
            text(&folder["path"]),
            if folder["cloned_already"] == true { " (there already)" } else { "" }
        ),
        Some("cwd") => text(&folder["path"]),
        Some("copy") => format!("a copy of {}", text(&folder["from"])),
        Some("no_folder") => "a folder of its own on the VM (--no-folder)".to_owned(),
        Some("new_empty") => "a new empty folder on the VM".to_owned(),
        Some("machine_default") => "the machine's default folder".to_owned(),
        _ => text(folder),
    };
    let mut lines = vec![
        "cmux chat --dry-run: nothing started".to_owned(),
        format!("  target   {} ({})", text(&plan["target"]), text(&plan["route"])),
        format!("  machine  {machine}"),
        format!("  folder   {folder}"),
        format!("  harness  {}", text(&plan["harness"])),
    ];
    for key in ["model", "effort", "mode", "name"] {
        if !plan[key].is_null() {
            lines.push(format!("  {key:<8} {}", text(&plan[key])));
        }
    }
    if plan["may_start_here_first"] == true {
        lines.push("  starts   here at once, then moves to the VM between turns".to_owned());
    }
    let command: Vec<String> = plan["command"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|word| shell_word(&text(word)))
        .collect();
    lines.push(format!("  runs     cmux {}", command.join(" ")));
    lines.join("\n") + "\n"
}

/// `word` as a shell reads it back: bare when safe, else single-quoted.
fn shell_word(word: &str) -> String {
    let safe = !word.is_empty()
        && word.chars().all(|c| c.is_ascii_alphanumeric() || "-_./:=@,+%".contains(c));
    if safe { word.to_owned() } else { format!("'{}'", word.replace('\'', "'\\''")) }
}

#[cfg(test)]
#[path = "dry_run_tests.rs"]
mod tests;
