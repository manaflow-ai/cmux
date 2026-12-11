//! The Chief's engine and turn stop: `cmux chief engine [--harness H]
//! [--model M] [--effort E]`, `cmux chief stop`, and the chat's `/model`,
//! `/effort` and Ctrl+C. They call `chief.engine.get`, `chief.engine.set`
//! and `chief.stop`, which only the owner's own connection may call.

use serde_json::{Map, Value, json};

use super::link::{Link, LinkError};
use super::messages::messages;
use super::{GlobalArgs, Session};
use crate::cli::OutputMode;
use cmux_json::JsonSet as _;

/// What `cmux chief engine|stop` asks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(in crate::cli) enum Control {
    /// Show the engine, or set the given fields (harness, model, effort).
    Engine(Vec<(String, String)>),
    /// Stop the turn and every subagent, or only the named subagent.
    Stop(Option<String>),
}

impl Session {
    /// The engine report after setting `changes` (none: just read it).
    pub(super) fn engine(&mut self, changes: &[(String, String)]) -> Result<Value, LinkError> {
        engine(&mut self.client.link, changes, None)
    }

    /// Stops the Chief's running turn; whether one was running.
    pub(super) fn stop(&mut self) -> Result<bool, LinkError> {
        stop(&mut self.client.link, None, None)
    }
}

/// `chief`: a Chief that is not the default (chief-brains-v1, cx-mbbee).
fn engine(
    link: &mut Link,
    changes: &[(String, String)],
    chief: Option<&str>,
) -> Result<Value, LinkError> {
    let mut params: Map<String, Value> =
        changes.iter().map(|(k, v)| (k.clone(), Value::String(v.clone()))).collect();
    if let Some(chief) = chief {
        params.insert("chief".into(), Value::String(chief.to_owned()));
    }
    if changes.is_empty() {
        return link.call("chief.engine.get", Value::Object(params), None);
    }
    let key = super::link::new_message_id();
    let result = link.call("chief.engine.set", Value::Object(params), Some(&key))?;
    Ok(result.get("value").cloned().unwrap_or(Value::Null))
}

fn stop(link: &mut Link, name: Option<&str>, chief: Option<&str>) -> Result<bool, LinkError> {
    let key = super::link::new_message_id();
    let mut params = match name {
        Some(name) => json!({"name": name}),
        None => json!({}),
    };
    if let Some(chief) = chief {
        params.set("chief", json!(chief));
    }
    let result = link.call("chief.stop", params, Some(&key))?;
    Ok(result.pointer("/value/stopped").and_then(Value::as_bool).unwrap_or(false))
}

/// One line for an engine report: `harness · model · effort`. An unset model names the model the
/// default runs (the "default" entry's `resolvedModel`, from acpmux), as the pickers do; "default"
/// only when the report names none (an older acpmux).
pub(super) fn engine_line(report: &Value) -> String {
    let engine = report.get("engine").unwrap_or(report);
    fn field(value: Option<&Value>) -> Option<&str> {
        value.and_then(Value::as_str).filter(|s| !s.is_empty() && *s != "default")
    }
    let text = |key: &str| field(engine.get(key)).unwrap_or("default");
    let model = field(engine.get("model"))
        .or_else(|| {
            let models = report.pointer("/offered/models").and_then(Value::as_array)?;
            let entry = models
                .iter()
                .find(|model| model.get("id").and_then(Value::as_str) == Some("default"))?;
            field(entry.get("resolvedModel"))
        })
        .unwrap_or("default");
    let mut line = format!("{} · {} · {}", text("harness"), model, text("effort"));
    if engine.get("speed").and_then(Value::as_str) == Some("fast") {
        line.push_str(" · fast");
    }
    // The permission mode the next Claude turn runs in (cmux#37392).
    if let Some(mode) = engine.get("permission_mode").and_then(Value::as_str) {
        line.push_str(&format!(" · {mode}"));
    }
    line
}

/// The text of a control refusal: an old daemon, or the brain's own reason.
pub(super) fn refusal(error: &LinkError) -> String {
    match error {
        LinkError::Rejected { code, .. } if code.starts_with("validation.invalid") => {
            messages().control_unsupported.to_owned()
        }
        // cx-tgf4h: agents are off in this build session (the daemon's typed refusal).
        LinkError::Rejected { code, .. } if code.ends_with(cmux_tui_core::agent_launch::REASON) => {
            messages().agents_disabled.to_owned()
        }
        // The code with its reason, then the daemon's own words (cx-8mla8).
        LinkError::Rejected { code, message } => format!("{code}: {message}"),
        other => other.to_string(),
    }
}

/// `cmux chief engine|stop`: one call on the current session, no chat.
pub(super) fn run(
    global: &GlobalArgs,
    chief_home: Option<&std::path::Path>,
    control: &Control,
    chief: Option<&str>,
    output: OutputMode,
) -> i32 {
    // The Chief home's owner, as the chat finds it; nothing is started (a
    // Chief that does not run has no engine to show or turn to stop).
    let socket = match super::target(global, chief_home) {
        Ok(super::Target::Explicit(socket, derived)) => (socket, derived),
        Ok(super::Target::Home(home)) => match home.socket() {
            Ok(socket) => (socket, true),
            Err(error) => {
                eprintln!("cmux: {error}");
                return 2;
            }
        },
        Err((code, message)) => {
            eprintln!("cmux: {message}");
            return code;
        }
    };
    let mut link = match Link::connect(&socket.0, socket.1) {
        Ok(link) => link,
        Err(error) => {
            eprintln!("{}", super::super::wire::connect_failure(&socket.0, &error));
            return 3;
        }
    };
    let answer = match control {
        Control::Engine(changes) => engine(&mut link, changes, chief),
        Control::Stop(name) => {
            stop(&mut link, name.as_deref(), chief).map(|stopped| json!({"stopped": stopped}))
        }
    };
    match answer {
        Ok(value) if super::json_output(output) => {
            println!("{value}");
            0
        }
        Ok(value) => {
            let m = messages();
            match control {
                Control::Engine(_) => println!("{}", engine_line(&value)),
                Control::Stop(_) if value["stopped"] == true => println!("{}", m.stop_sent),
                Control::Stop(_) => println!("{}", m.stop_idle),
            }
            0
        }
        Err(LinkError::Transport(message)) => {
            eprintln!("cmux: {message}");
            3
        }
        Err(error) => {
            eprintln!("cmux: {}", refusal(&error));
            1
        }
    }
}
